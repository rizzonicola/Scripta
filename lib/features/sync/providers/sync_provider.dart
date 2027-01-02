import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random;
import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
// Riverpod 3: StateNotifier/StateNotifierProvider sono "legacy" (spostati in
// questo import separato, non rimossi). SyncNotifier resta deliberatamente
// una StateNotifier: implementa il protocollo di sync (payload, endpoint,
// retry, risoluzione LWW) 1:1 speculare al backend Go — la logica NON viene
// toccata in questa modernizzazione, solo l'import necessario a compilare.
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_riverpod/legacy.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;
import 'package:uuid/uuid.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/database/attachments_dao.dart';
import '../../../core/database/folders_dao.dart';
import '../../../core/database/notes_dao.dart';
import '../../../core/database/sync_meta_dao.dart';
import '../../../core/events/note_mutation_events.dart';
import '../../../core/l10n/app_localizations.dart';
import '../../../core/services/local_network_permission_service.dart';
import '../../../core/services/secure_storage_provider.dart';
import '../../../core/services/secure_storage_service.dart';
import '../../../core/services/session_state_service.dart';
import '../../../features/sync/services/sync_api_service.dart';
import '../../../core/utils/perf_marks.dart';
import '../../attachments/providers/attachment_services_provider.dart';
import '../../attachments/services/attachment_transfer_service.dart'
    show TransferError, WebDavTransferFailure;
import '../../attachments/services/pdf_position_store.dart';
import '../../folders/providers/folder_provider.dart';
import '../../notes/providers/notes_provider.dart';
import '../../settings/providers/settings_provider.dart';
import '../models/sync_config.dart';
import '../models/sync_models.dart';
import '../webdav/webdav_attachment_adapter.dart';
import '../../../core/utils/server_url.dart'
    show
        ServerUrlException,
        ServerUrlProblem,
        cleanServerUrl,
        isHttpOutsideLocalAllowlist,
        isUnencryptedHttpServerUrl;
import '../webdav/webdav_client.dart';
import '../webdav/webdav_connect.dart';
import '../webdav/webdav_errors.dart';
import '../webdav/webdav_merge.dart' show WebDavMassDeletionGuard;
import '../webdav/webdav_runner.dart';
import '../webdav/webdav_state_store.dart';
import 'sync_settings_gateway.dart';

export '../webdav/webdav_connect.dart'
    show WebDavConnectError, WebDavConnectException, WebDavConnectPreview;

final Provider<SyncApiService> syncApiServiceProvider =
    Provider<SyncApiService>((ref) {
      final service = SyncApiService.withLocalizations(
        // Letto a richiesta in corso, mai in costruzione: nessun ciclo
        // col provider che costruisce il notifier.
        allowHttpOutsideLocalAllowlist: () =>
            !ref.read(syncProvider).restrictHttpToLocalNetwork,
        localizations: () {
          final locale =
              ref.read(settingsProvider).locale ??
              PlatformDispatcher.instance.locale;
          return switch (locale.languageCode) {
            'it' => lookupAppLocalizations(const Locale('it')),
            'fr' => lookupAppLocalizations(const Locale('fr')),
            _ => lookupAppLocalizations(const Locale('en')),
          };
        },
      );
      ref.onDispose(service.close);
      return service;
    });

/// Istantanea di "quanto è già riuscito" per la regola sull'indicatore
/// Online/Offline: vedi [SyncNotifier._reachabilityMark].
typedef _ReachabilityMark = ({int successes, DateTime? lastSync});

/// Esito di un tentativo di rinnovo della sessione. Distinguere "token
/// rifiutato" da "server non raggiungibile" evita di cancellare le credenziali
/// quando il refresh fallisce per rete o per un 5xx temporaneo.
enum _RefreshOutcome { success, invalid, blocked, unavailable }

/// Conteggi mostrati prima del wipe per cambio account (DATA-01/UX-01):
/// quanto verrebbe cancellato da questo dispositivo e quante modifiche non
/// sono ancora state sincronizzate (quelle, se cancellate, sono perse).
class AccountSwitchWipeInfo {
  const AccountSwitchWipeInfo({
    required this.notes,
    required this.folders,
    required this.attachments,
    required this.unsynced,
  });

  final int notes;
  final int folders;
  final int attachments;

  /// Righe `dirty` (note + cartelle + allegati) mai confermate dal server.
  final int unsynced;

  int get total => notes + folders + attachments;
}

/// Conferma richiesta prima di un login che azzererebbe la libreria locale
/// perché l'identità (server|utente) cambia o non è attribuibile. Restituire
/// `false` annulla il login SENZA toccare dati né sessione precedente.
typedef AccountSwitchConfirmation = Future<bool> Function(
  AccountSwitchWipeInfo info,
);

/// Un `full_resync` bloccato dalla guardia DATA-04/SEC-06: quante righe
/// pulite locali eliminerebbe, per categoria, su quante righe pulite locali
/// esistono. La UI lo mostra con un'azione esplicita di accettazione
/// ([SyncNotifier.acceptPendingFullResync]); finché non viene accettato,
/// nessuna parte della risposta viene applicata e il cursore non avanza.
///
/// Oltre ai conteggi mostrati, porta l'impronta (id → hash dei campi) di
/// OGNI riga che verrebbe eliminata: l'accettazione vale solo per quelle
/// righe in quella versione (review-02 P1-3). Se nel frattempo l'utente
/// crea o modifica una riga che il giro accettato eliminerebbe, l'impronta
/// non combacia più e la guardia ri-blocca con i nuovi conteggi, invece di
/// cancellare dati mai mostrati nella conferma.
class FullResyncConfirmation {
  const FullResyncConfirmation({
    required this.notesToDelete,
    required this.cleanNotes,
    required this.foldersToDelete,
    required this.cleanFolders,
    required this.attachmentsToDelete,
    required this.cleanAttachments,
    this.noteDeletions = const {},
    this.folderDeletions = const {},
    this.attachmentDeletions = const {},
  });

  final int notesToDelete;
  final int cleanNotes;
  final int foldersToDelete;
  final int cleanFolders;
  final int attachmentsToDelete;
  final int cleanAttachments;

  /// Impronte delle righe da eliminare, per categoria (id → hash).
  final Map<String, String> noteDeletions;
  final Map<String, String> folderDeletions;
  final Map<String, String> attachmentDeletions;

  int get totalToDelete =>
      notesToDelete + foldersToDelete + attachmentsToDelete;

  /// Vero se ogni eliminazione di [other] era già compresa in questa
  /// conferma, nella stessa versione della riga. Un sottoinsieme è
  /// accettabile (il server nel frattempo elenca qualche riga in più:
  /// si elimina meno di quanto confermato); una riga nuova o modificata
  /// non lo è mai.
  bool coversDeletionsOf(FullResyncConfirmation other) {
    bool covered(Map<String, String> accepted, Map<String, String> current) =>
        current.entries.every((e) => accepted[e.key] == e.value);
    return covered(noteDeletions, other.noteDeletions) &&
        covered(folderDeletions, other.folderDeletions) &&
        covered(attachmentDeletions, other.attachmentDeletions);
  }
}

/// Finestra cumulativa anti rate-bypass della guardia full_resync
/// (review-02 P2-1): senza, una sequenza di `full_resync` ciascuno al 50%
/// svuoterebbe la libreria in pochi giri senza mai chiedere conferma,
/// perché il cursore avanza ogni volta. Qui si ricordano, per categoria e
/// per [_fullResyncWindow] giorni, quante righe pulite esistevano al primo
/// giro della finestra e quante ne sono state eliminate dai giri
/// successivi non confermati: oltre metà del totale iniziale (o oltre la
/// soglia assoluta cumulativa) scatta la stessa conferma esplicita.
/// Vive solo in memoria: un riavvio dell'app azzera la finestra (limite
/// dichiarato; la guardia per-giro resta comunque attiva).
class _FullResyncDeletionWindow {
  _FullResyncDeletionWindow(this.baselineClean, this.startedAt);

  /// Righe pulite al primo giro della finestra (aggiornata finché non è
  /// stata eliminata nessuna riga: una libreria cresciuta non deve
  /// ereditare una soglia calcolata su una libreria più piccola... né
  /// viceversa una soglia troppo alta).
  int baselineClean;
  int deleted = 0;
  DateTime startedAt;
}

/// Motore di sincronizzazione Local-First: Delta Sync Push/Pull con
/// risoluzione dei conflitti Last-Write-Wins, speculare 1:1 al protocollo
/// implementato da `SyncHandler.Sync` nel backend Go.
///
/// A differenza della generazione precedente, qui NON esiste alcuna nozione
/// di percorso: non c'è `_resolveRelativePath`, non c'è
/// `_collectAllFolderPaths`, non c'è `pendingOldRelativePath`, non c'è un
/// meccanismo di tombstone separato basato sul nome file. Tutto ruota
/// attorno a un cursore intero (`last_synced_at`, stamp del SERVER salvato in
/// [SyncMetaDao], usato solo per la pull) e al flag locale `dirty` (cosa
/// inviare). `updated_at` (orologio del client) serve solo alla risoluzione LWW.
class SyncNotifier extends StateNotifier<SyncConfig>
    implements SyncSettingsGateway {
  static const _prefLaunchSync = AppConstants.prefSyncOnLaunch;
  static const _prefLifecycleSync = AppConstants.prefSyncOnLifecycle;
  static const _prefNoteSwitchSync = AppConstants.prefSyncOnNoteSwitch;
  static const _prefInactivitySync = AppConstants.prefSyncOnInactivity;
  static const _prefInactivitySeconds = AppConstants.prefSyncInactivitySeconds;
  static const _prefLastSyncTime = AppConstants.prefLastSyncTime;
  static const _prefLastOnline = AppConstants.prefLastOnline;
  static const _prefSyncOrdering = AppConstants.prefSyncOrdering;
  static const _prefRestrictHttpToLocalNetwork =
      AppConstants.prefRestrictHttpToLocalNetwork;
  static const _prefOrderingSnapshot = AppConstants.prefOrderingSnapshot;
  static const _prefOrderingVersion = AppConstants.prefOrderingVersion;
  static const _prefQuotaExceeded = AppConstants.prefQuotaExceeded;

  /// Scadenza del token (millisecondi Unix), calcolata dall'`expires_at` della
  /// login (Y-13-A). Non è un segreto: sta fra le preferenze.
  static const _prefTokenExpiresAt = AppConstants.prefTokenExpiresAt;

  /// Margine con cui un token si considera «in scadenza» rispetto all'orologio
  /// locale.
  static const int _tokenExpirySkewMs = 60 * 1000;

  /// Da questa quantità di testo da inviare (caratteri del contenuto delle
  /// note) un upload è «grosso»: vale la pena verificare il token PRIMA di
  /// spedire megabyte per ricevere un 401.
  static const int _largeUploadChars = 256 * 1024;

  /// Number of sequential attempts made before a connection/network failure
  /// is considered final and the status indicator flips to Offline.
  static const int _maxRetryAttempts = 3;

  /// Base del backoff fra i tentativi (raddoppia a ogni tentativo, con jitter).
  static const Duration _retryDelay = Duration(milliseconds: 1500);

  /// Tetto di una singola attesa fra due tentativi.
  static const Duration _retryMaxDelay = Duration(seconds: 15);

  /// Tetto della somma delle attese di una stessa operazione: oltre, si rinuncia
  /// subito (il prossimo trigger o il watchdog riproveranno) invece di tenere
  /// l'utente in attesa. Vale anche per un `Retry-After` troppo lungo.
  static const Duration _retryBudget = Duration(seconds: 20);

  /// Budget complessivo del login interattivo, comprensivo di timeout, retry e
  /// attese. Oltre questo limite il pulsante torna attivo e l'utente vede
  /// l'errore, invece di restare in caricamento a tempo indefinito.
  static const Duration _defaultLoginBudget = Duration(seconds: 10);

  /// Interval for the background connectivity watchdog that keeps the
  /// online/offline indicator accurate even when no sync is otherwise
  /// triggered (e.g. the user isn't editing notes).
  static const Duration _connectivityPollInterval = Duration(seconds: 25);

  /// Quanti giri di sync "di recupero" consecutivi si accettano al massimo
  /// dopo il primo, per le richieste arrivate mentre una sync era in corso
  /// (vedi [_resyncRequested]). Il limite evita che trigger continui (es.
  /// digitazione con sync su inattività) tengano il motore occupato
  /// indefinitamente.
  static const int _maxFollowUpRounds = 2;

  /// Guardia DATA-04/SEC-06: un `full_resync` che eliminerebbe più di metà
  /// delle righe pulite locali di una categoria (note, cartelle o allegati)
  /// non viene applicato senza conferma esplicita. La soglia è per categoria,
  /// non solo sul totale: altrimenti un azzeramento completo degli allegati
  /// resterebbe nascosto da molte note conservate. Nessun minimo assoluto:
  /// `full_resync` è un evento raro (cursore oltre la retention dei
  /// tombstone o server ripristinato), quindi chiedere conferma anche per
  /// poche righe costa poco e chiude il bypass «una sola riga presente».
  /// Esattamente metà NON blocca (cancellare 1 nota su 2 da un altro
  /// dispositivo resta un flusso normale).
  static const double _fullResyncMaxDeleteFraction = 0.5;

  /// Soglia assoluta complementare: anche sotto il 50%, eliminare più di
  /// [_fullResyncMaxDeleteAbsolute] righe pulite in un solo giro è un evento
  /// abbastanza distruttivo da meritare conferma (es. 400 note su 1.000).
  static const int _fullResyncMaxDeleteAbsolute = 100;

  /// Durata della finestra cumulativa (vedi [_FullResyncDeletionWindow]):
  /// eliminazioni da `full_resync` non confermate si sommano per una
  /// settimana; oltre, la baseline si ricalcola sul giro successivo.
  static const Duration _fullResyncWindow = Duration(days: 7);

  /// Plausibilità del cursore `server_time` (SEC-05): oltre 7 giorni nel
  /// futuro rispetto all'orologio locale la risposta viene rifiutata senza
  /// applicare nulla. 7 giorni assorbono qualunque clock skew moderato di un
  /// server legittimo (minuti/ore) e un fuso orario sbagliato, ma fermano il
  /// cursore «anno 2100» che renderebbe il client cieco in pull per sempre.
  static const int _serverTimeMaxFutureMs = 7 * 24 * 60 * 60 * 1000;

  final Ref _ref;
  final SyncApiService _apiService;
  final SecureStorageService _secureStorage;
  final FoldersDao _foldersDao;
  final NotesDao _notesDao;
  final AttachmentsDao _attachmentsDao;
  final SyncMetaDao _syncMetaDao;
  SyncSettingsGatewayRegistry? _settingsGatewayRegistry;
  NoteMutationEvents? _noteMutationEvents;
  Timer? _inactivityTimer;
  Timer? _noteSwitchDebounceTimer;
  Timer? _folderStructureDebounceTimer;
  Timer? _orderingDebounceTimer;
  Timer? _noteMutationDebounceTimer;
  Timer? _attachmentsDebounceTimer;
  AttachmentSyncBridge? _attachmentBridge;
  Timer? _connectivityTimer;

  /// Factory client HTTP WebDAV iniettabile nei test (fake stateful).
  final WebDavHttpClientFactory? _webDavHttpClientFactory;

  /// Permesso Android di rete locale (ACCESS_LOCAL_NETWORK): senza,
  /// con targetSdk 37 le connessioni verso la LAN restano in timeout.
  final LocalNetworkPermissionService _localNetworkPermission;

  /// Scrittura della preferenza di restrizione http, iniettabile nei
  /// test per simulare un fallimento di persistenza. Null =
  /// SharedPreferences reale.
  final Future<bool> Function(bool value)? _restrictHttpPreferenceWriter;

  /// Ultimo errore WebDAV tipizzato (in [SyncConfig], così la UI si
  /// ricostruisce e lo localizza): getter di compatibilità.
  WebDavErrorKind? get lastWebDavErrorKind => state.webdavErrorKind;
  WebDavConnectError? get lastWebDavConnectError => state.webdavConnectError;

  /// 401/403 WebDAV: credenziali conservate, niente retry automatici né
  /// watchdog che alimenti il contatore anti brute-force di Nextcloud.
  /// Si azzera a collegamento o sync manuale.
  bool _webDavAuthBlocked = false;

  /// Fusione vault confermata in anteprima: vale per un solo giro.
  bool _webDavVaultAdoptionApproved = false;

  /// Transizione di identità in corso (login/connect/disconnect/logout):
  /// token del proprietario, null fuori transizione. Mentre è attiva
  /// nessun trigger (automatico o manuale) parte: `isSyncing` da solo
  /// non basta, perché un giro vecchio che finisce durante lo switch
  /// lo azzera e un trigger automatico partirebbe con le VECCHIE
  /// credenziali ma la NUOVA generazione, superando i controlli di
  /// sessione. I trigger arrivati in transizione si accodano e vengono
  /// serviti a transizione chiusa (o dal primo giro del nuovo login).
  Object? _transitionToken;
  bool _resyncQueuedDuringTransition = false;

  /// Un trigger accodato (in transizione o dietro un giro in volo) era
  /// manuale: va servito come manuale, altrimenti un auth-blocked della
  /// nuova identità non si sbloccherebbe mai con quel tocco dell'utente.
  bool _resyncQueuedManual = false;

  /// Giri di sync realmente in volo, a prescindere da `isSyncing`: uno
  /// switch azzera il flag mentre il giro vecchio (stale) sta ancora
  /// girando, e il drain di un abort non deve partire in concorrenza
  /// con lui sugli stessi dati. Chi arriva con un giro in volo si
  /// accoda e viene servito a giro finito.
  int _roundsInFlight = 0;

  /// Il drain di chiusura transizione si è accodato dietro un giro
  /// stale: va servito anche se quel giro fallisce (è una richiesta
  /// della nuova identità, non un recupero del giro fallito — per
  /// quelli vale la regola storica: dopo un fallimento non si insiste).
  bool _drainQueuedBehindRound = false;

  /// Identità WebDAV attiva (URL+username+cartella), aggiornata solo
  /// quando lo switch è applicato: `isCurrent` del runner e i blob la
  /// confrontano con le credenziali lette, così credenziali vecchie
  /// lette in una finestra di switch non risultano mai correnti.
  String? _activeWebDavIdentity;

  /// Reset del posizionamento in corso: finché è vero il toggle
  /// [setSyncOrdering] è ignorato (la UI lo disabilita anche). Sul
  /// WebDAV spegnerlo dopo la riverifica ma prima del giro
  /// escluderebbe l'ordering dal manifest: locale azzerato, nessuna
  /// pubblicazione, successo dichiarato falso.
  bool _orderingResetInProgress = false;

  Object _beginTransition() {
    final token = Object();
    _transitionToken = token;
    // Una richiesta già accodata dietro un giro in volo (manuale o
    // drain) diventa accodata a QUESTA transizione: se la transizione
    // si sovrappone al giro, la sua chiusura deve servirla (drain) o
    // assorbirla col primo giro, mai perderla azzerando solo il flag
    // manuale perché non era nata durante la transizione.
    if (_resyncRequested || _drainQueuedBehindRound) {
      _resyncQueuedDuringTransition = true;
    }
    return token;
  }

  /// Chiude la transizione [token] (solo se è ancora la sua: una
  /// transizione più recente vince). Con [drain] serve un trigger
  /// accodato durante la transizione; senza, lo assorbe (il primo giro
  /// del login/connect lo copre già).
  void _endTransition(Object token, {bool drain = true}) {
    if (!identical(_transitionToken, token)) return;
    _transitionToken = null;
    // La coda è una sola, comunque sia nata: durante la transizione,
    // dietro un giro in volo o come drain già accodato dietro quel
    // giro. I flag si azzerano TUTTI qui: se il drain si riaccoda
    // (giro stale in volo o nuova transizione partita prima della
    // microtask) li reimposta triggerSync, senza residui fantasma.
    final queued =
        _resyncQueuedDuringTransition ||
        _resyncRequested ||
        _drainQueuedBehindRound;
    final manual = _resyncQueuedManual;
    _resyncQueuedDuringTransition = false;
    _resyncRequested = false;
    _resyncQueuedManual = false;
    _drainQueuedBehindRound = false;
    if (!drain || !queued || !mounted || !state.isAuthenticated) {
      // Senza drain il primo giro del login/connect (o il logout)
      // copre l'accodato; da disconnessi la coda è semplicemente
      // chiusa. In entrambi i casi nessun flag resta appeso.
      return;
    }
    // Niente controllo su isSyncing: se un giro stale è ancora in volo
    // triggerSync si accoda dietro di lui invece di partire in
    // concorrenza (e di perdere la richiesta, come prima).
    unawaited(
      Future<void>.microtask(
        () => triggerSync(manual: manual, fromTransitionDrain: true),
      ),
    );
  }

  bool get _inTransition => _transitionToken != null;

  static const _transportMetaKey = 'transport:v1:selected';
  static const _webDavDeviceIdMetaKey = 'webdav:v1:device-id';

  /// Ultima versione del blob di posizionamento vista dal server e impronta
  /// canonica dell'ultimo stato sincronizzato. Il confronto con l'impronta
  /// locale dice se ci sono modifiche di posizionamento da inviare.
  int _orderingVersion = 0;
  String _orderingSnapshot = _emptyOrderingJson;

  /// Forma canonica del blob vuoto (vedi [_encodeOrdering]).
  static const String _emptyOrderingJson =
      '{"folder_orders":{},"folders":{},"sort_modes":{}}';

  /// Vero se un trigger (cambio nota, modifica cartelle, inattività,
  /// lifecycle...) è arrivato MENTRE una sync era già in corso. Prima quel
  /// trigger veniva semplicemente scartato: una modifica fatta dopo la lettura
  /// delle righe `dirty` del giro in corso restava non inviata fino al
  /// trigger successivo (anche molto più tardi, o mai se l'utente smetteva di
  /// interagire). Ora la richiesta viene ricordata e, a sync riuscita, si
  /// esegue un solo giro di recupero (vedi [triggerSync]).
  bool _resyncRequested = false;

  /// Quante richieste di rete "leggere" (health check e impostazioni) sono
  /// riuscite finora. Serve SOLO all'indicatore Online/Offline, insieme a
  /// `lastSyncTime` (che `_runSync` aggiorna solo a giro riuscito): vedi
  /// [_reachabilityMark].
  int _networkSuccessCount = 0;

  /// Ultimo valore di [SyncConfig.isOnline] scritto su disco. Evita di
  /// riscrivere la preferenza ad ogni poll di connettività quando non cambia.
  bool? _lastPersistedOnline;

  /// Istantanea di "quanto è già riuscito", da prendere PRIMA di inviare una
  /// richiesta che potrebbe scrivere `isOnline: false`.
  ///
  /// PERCHÉ: all'avvio health check, impostazioni e sync partono insieme e
  /// terminano in ordine imprevedibile. Un health check che fallisce dopo 15 s
  /// non deve riportare a Offline un indicatore che nel frattempo una sync (o
  /// un'altra richiesta) riuscita ha già messo Online: il server era
  /// raggiungibile. Chi sta per scrivere `isOnline: false` verifica con
  /// [_reachedServerSince]: se qualcosa è riuscito dopo la partenza della sua
  /// richiesta, il suo esito negativo è "vecchio" e non si scrive. Un
  /// fallimento senza alcun successo nel frattempo abbassa l'indicatore come
  /// sempre.
  ///
  /// La sync si riconosce da `lastSyncTime`, che cambia solo quando un giro
  /// riesce: così la regola non richiede NESSUNA modifica dentro `_runSync`
  /// (LWW, `dirty`, cursore e tombstone restano intatti).
  _ReachabilityMark _reachabilityMark() =>
      (successes: _networkSuccessCount, lastSync: state.lastSyncTime);

  /// Vero se, da quando è stata presa [mark], una richiesta è riuscita.
  bool _reachedServerSince(_ReachabilityMark mark) =>
      _networkSuccessCount != mark.successes ||
      state.lastSyncTime != mark.lastSync;

  /// Ricorda l'ultimo stato Online/Offline per il prossimo avvio. È
  /// intenzionalmente best effort: un errore di SharedPreferences non deve
  /// interferire con la sync o con l'indicatore.
  void _rememberOnline(bool value) {
    if (_lastPersistedOnline == value) return;
    _lastPersistedOnline = value;
    unawaited(_persistOnline(value));
  }

  Future<void> _persistOnline(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefLastOnline, value);
    } catch (_) {
      _lastPersistedOnline = null;
    }
  }

  late final Future<void> initialized;

  /// L'utente ha già toccato lo switch restrizione http in questa
  /// sessione: l'init, che legge la pref all'inizio ma applica lo
  /// stato dopo letture lunghe, non deve sovrascrivere quel toggle
  /// con il valore stantio (fail-open se aveva riattivato la
  /// restrizione mentre la pref su disco era ancora spenta).
  bool _restrictHttpToggled = false;

  /// Attesa fra due tentativi e sorgente del jitter: sostituibili nei test.
  final Future<void> Function(Duration) _retryWait;
  final Random _random;

  /// Limite complessivo del login interattivo (vedi [_defaultLoginBudget]).
  final Duration loginBudget;

  /// Capability annunciate dal server, per URL (Y-14). Si aggiornano a ogni
  /// risposta 200 di sync. Una risposta senza `caps` registra un null
  /// esplicito: "note e assenti" (server vecchio) resta distinto da
  /// "mai viste" (chiave assente), così un'azione esplicita sugli
  /// allegati non chiede il prompt LAN a ogni tentativo su un server
  /// che le caps non le annuncerà mai.
  final Map<String, ServerCaps?> _capsByUrl = {};
  final _uuid = const Uuid();

  /// Cambia a ogni login/logout/401: una risposta partita nella sessione
  /// precedente non deve essere applicata alla sessione corrente (né far
  /// scattare un logout della nuova sessione con un 401 ormai vecchio).
  int _sessionGeneration = 0;

  /// Refresh in corso (single-flight): più richieste che ricevono 401 quasi
  /// insieme devono condividere un solo rinnovo, altrimenti la seconda
  /// rotazione userebbe un refresh token già consumato e revocherebbe la
  /// famiglia. La generazione evita di riusare il future di una sessione
  /// precedente.
  Future<_RefreshOutcome>? _refreshInFlight;
  int? _refreshGeneration;

  /// Identifica il trigger di sync attualmente proprietario di `isSyncing`.
  /// Un trigger vecchio non deve azzerare il flag di uno nuovo partito dopo
  /// un login (che azzera `isSyncing` mentre una sync precedente è in volo).
  int _syncTriggerId = 0;

  /// `full_resync` bloccato in attesa di conferma (DATA-04/SEC-06), o null.
  /// Vive sul notifier e non in [SyncConfig] (modello condiviso): la UI lo
  /// legge a ogni rebuild indotto dal cambio di stato che accompagna il
  /// blocco. [_fullResyncAccepted] è l'accettazione esplicita dell'utente:
  /// lo snapshot mostrato (conteggi + impronte delle righe da eliminare),
  /// valida una sola volta, solo per lo stesso cursore/server e solo se le
  /// eliminazioni del giro accettato sono comprese in quelle mostrate
  /// (review-02 P1-3); altrimenti la guardia ri-blocca con i nuovi dati.
  FullResyncConfirmation? _pendingFullResync;
  FullResyncConfirmation? _fullResyncAccepted;
  int? _fullResyncAcceptedCursor;
  String? _fullResyncAcceptedServerUrl;

  /// Finestre cumulative per categoria ('notes'/'folders'/'attachments'),
  /// vedi [_FullResyncDeletionWindow].
  final Map<String, _FullResyncDeletionWindow> _fullResyncWindows = {};

  /// Il `full_resync` bloccato in attesa di conferma, se presente.
  FullResyncConfirmation? get pendingFullResync => _pendingFullResync;

  /// L'utente accetta il `full_resync` bloccato: la prossima sync lo applica
  /// (una volta sola), purché elimini solo righe già mostrate in questa
  /// conferma e non modificate nel frattempo. Senza un blocco pendente non
  /// fa nulla.
  Future<bool> acceptPendingFullResync() async {
    final pending = _pendingFullResync;
    if (pending == null || !state.isAuthenticated) return false;
    // Snapshot per rollback: se la lettura di cursore/credenziali
    // fallisce, l'accettazione non deve restare armata a metà né il
    // blocco pendente sparire dalla UI. L'errore è un esito (false),
    // non un'eccezione per il chiamante.
    final previousAccepted = _fullResyncAccepted;
    final previousCursor = _fullResyncAcceptedCursor;
    final previousServerUrl = _fullResyncAcceptedServerUrl;
    try {
      _fullResyncAccepted = pending;
      _fullResyncAcceptedCursor = await _syncMetaDao.getSyncCursor();
      if (state.isWebDav) {
        final credentials = await _secureStorage.getWebDavCredentials();
        _fullResyncAcceptedServerUrl = credentials == null
            ? null
            : _webDavIdentity(credentials);
      } else {
        _fullResyncAcceptedServerUrl = state.serverUrl;
      }
    } catch (_) {
      _fullResyncAccepted = previousAccepted;
      _fullResyncAcceptedCursor = previousCursor;
      _fullResyncAcceptedServerUrl = previousServerUrl;
      return false;
    }
    _pendingFullResync = null;
    try {
      return await triggerSync();
    } catch (_) {
      return false;
    }
  }

  /// L'utente sceglie di conservare i dati locali: il blocco pendente sparisce
  /// dalla UI, ma nessuna accettazione viene registrata — la prossima sync
  /// che riceve lo stesso `full_resync` lo bloccherà di nuovo.
  void dismissPendingFullResync() {
    if (_pendingFullResync == null) return;
    _pendingFullResync = null;
    if (mounted) {
      state = state.copyWith(
        lastSyncMessage: () => null,
        lastSyncMessageKind: () => SyncMessageKind.warning,
        lastSyncMessageReason: () => SyncMessageReason.fullResyncKept,
      );
    }
  }

  /// Chiude blocco/accettazione. La finestra cumulativa NON si azzera a
  /// ogni giro riuscito (è proprio la sequenza di giri a dover essere
  /// sommata): si azzera solo a cambio sessione/account, o dopo che
  /// l'utente ha confermato esplicitamente un blocco
  /// ([resetDeletionWindow]).
  void _clearFullResyncGate({bool resetDeletionWindow = false}) {
    _pendingFullResync = null;
    _fullResyncAccepted = null;
    _fullResyncAcceptedCursor = null;
    _fullResyncAcceptedServerUrl = null;
    if (resetDeletionWindow) _fullResyncWindows.clear();
  }

  bool _isCurrentSession(int generation) =>
      mounted && generation == _sessionGeneration;

  /// Serializza le scritture delle credenziali: due login/logout che si
  /// incrociano non devono mescolare token, URL e username nella secure
  /// storage (es. token della sessione A con server della sessione B).
  Future<void> _sessionWriteQueue = Future<void>.value();

  Future<T> _withSessionWriteLock<T>(Future<T> Function() action) async {
    final previous = _sessionWriteQueue;
    final gate = Completer<void>();
    _sessionWriteQueue = gate.future;
    await previous;
    try {
      return await action();
    } finally {
      gate.complete();
    }
  }

  SyncNotifier(
    this._ref,
    this._apiService,
    this._secureStorage, {
    FoldersDao? foldersDao,
    NotesDao? notesDao,
    AttachmentsDao? attachmentsDao,
    SyncMetaDao? syncMetaDao,
    Future<void> Function(Duration)? retryWait,
    Random? random,
    this._webDavHttpClientFactory,
    LocalNetworkPermissionService? localNetworkPermission,
    this.loginBudget = _defaultLoginBudget,
    this._restrictHttpPreferenceWriter,
  }) : _foldersDao = foldersDao ?? FoldersDao(),
       _notesDao = notesDao ?? NotesDao(),
       _attachmentsDao = attachmentsDao ?? AttachmentsDao(),
       _syncMetaDao = syncMetaDao ?? SyncMetaDao(),
       _localNetworkPermission =
           localNetworkPermission ?? const LocalNetworkPermissionService(),
       _retryWait = retryWait ?? Future<void>.delayed,
       _random = random ?? Random(),
       super(const SyncConfig()) {
    final registry = _ref.read(syncSettingsGatewayProvider);
    registry.register(this);
    _settingsGatewayRegistry = registry;
    final mutationEvents = _ref.read(noteMutationEventsProvider);
    mutationEvents.addListener(_onNoteMutationCommitted);
    _noteMutationEvents = mutationEvents;
    // Hook verso il modulo allegati (vedi AttachmentSyncBridge): token e
    // rinnovo sessione per i trasferimenti, pubblicazione dopo un upload.
    final bridge = _ref.read(attachmentSyncBridgeProvider);
    bridge.authorized = authorizedCall;
    bridge.localNetworkGate = (interactive) async {
      final generation = _sessionGeneration;
      final LocalNetworkPermissionResult gate;
      try {
        gate = await _localNetworkGate(interactive: interactive);
      } catch (_) {
        // Credenziali illeggibili: nessuna rete, ma non è un rifiuto
        // LAN da annunciare come tale.
        return false;
      }
      final allowed = _gateAllowed(gate);
      if (!allowed &&
          _isCurrentSession(generation) &&
          mounted &&
          state.isAuthenticated &&
          !_inTransition) {
        _reportGateBlocked(gate);
      }
      return allowed;
    };
    bridge.allowHttpOutsideLocalAllowlist = () =>
        !state.restrictHttpToLocalNetwork;
    bridge.canTransfer = () =>
        state.isAuthenticated &&
        !_inTransition &&
        // Auth-blocked: la pump non deve martellare credenziali
        // rifiutate (contatore anti brute-force); si sblocca con sync
        // manuale o ricollegamento.
        !(state.isWebDav && _webDavAuthBlocked) &&
        (state.isWebDav || serverSupportsAttachments);
    // Bloccato SOLO dalle caps non ancora note (nessuna sync riuscita
    // in questa sessione): un'azione esplicita sugli allegati può
    // chiedere il permesso LAN, altrimenti il prompt non comparirebbe
    // mai prima della prima sync. Transizione/auth-blocked/disconnesso
    // restano senza prompt.
    bridge.transferBlockedOnlyByUnknownCaps = () =>
        state.isAuthenticated &&
        !_inTransition &&
        !state.isWebDav &&
        !_capsByUrl.containsKey(_capsKey(state.serverUrl));
    bridge.onUploaded = onAttachmentsChanged;
    bridge.onQuotaExceeded = markQuotaExceededFromTransfer;
    bridge.isWebDavTransport = () => state.isWebDav;
    bridge.webdavUpload = _webDavBlobUpload;
    bridge.webdavDownload = _webDavBlobDownload;
    _attachmentBridge = bridge;
    initialized = _init();
  }

  /// Capability del server corrente, come annunciate nell'ULTIMA risposta 200
  /// di sync. Null se non ancora note (nessuna sync riuscita con questo URL in
  /// questa sessione) o se il server non le annuncia (2.1.0 e precedenti):
  /// in entrambi i casi nessuna funzione opzionale va usata.
  ServerCaps? get serverCaps => state.isWebDav
      ? const ServerCaps(proto: 1, flags: {'attachments': true})
      : _capsByUrl[_capsKey(state.serverUrl)];

  /// Vero se il server corrente annuncia `caps.attachments` (contratto
  /// attachments-v1). Falso finché non c'è una sync riuscita con questo URL.
  bool get serverSupportsAttachments => state.isWebDav
      ? state.isAuthenticated
      : (serverCaps?.has('attachments') ?? false);

  /// Richiesta autenticata per i trasferimenti dei blob: delega a
  /// [_authorizedRequest] (stesso rinnovo del token su 401 della sync).
  Future<T> authorizedCall<T>(
    Future<T> Function(String baseUrl, String token) request,
  ) {
    if (state.isWebDav) {
      // Le rotte blob del backend non esistono sul trasporto WebDAV:
      // gli allegati passano dall'adattatore (bridge.webdavUpload).
      throw const SyncApiException(
        'Sessione non disponibile',
        401,
        [],
        'invalid_token',
      );
    }
    // La destinazione è catturata ora, ma il token viene rilasciato solo se
    // coincide col server della sessione salvata (SEC-03): una divergenza
    // stato/storage non deve mai mandare il Bearer al server sbagliato.
    final serverUrl = state.serverUrl;
    return _authorizedRequest<T>(
      expectedServerUrl: serverUrl,
      (token) => request(serverUrl, token),
    );
  }

  /// Un allegato è stato creato/modificato/eliminato o un upload è finito:
  /// pianifica una sync (con debounce, come per le note).
  void onAttachmentsChanged() {
    if (!state.isAuthenticated) return;
    _attachmentsDebounceTimer?.cancel();
    _attachmentsDebounceTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted && state.isAuthenticated) {
        unawaited(triggerSync(manual: false));
      }
    });
  }

  /// Il server ha rifiutato un upload per quota esaurita: stesso stato
  /// "quota esaurita" già usato dal ramo sync. Un upload partito nella
  /// sessione precedente può fallire per quota DOPO logout/endSession
  /// (o durante la transizione di identità, quando `isAuthenticated`
  /// è ancora vero): quel fallimento non deve riaccendere banner e
  /// flag persistito appena azzerati, né attribuire la quota del
  /// vecchio account al nuovo. Stessa guardia auth di `canTransfer`.
  void markQuotaExceededFromTransfer() {
    if (!mounted ||
        state.quotaExceeded ||
        !state.isAuthenticated ||
        _inTransition ||
        (state.isWebDav && _webDavAuthBlocked)) {
      return;
    }
    state = state.copyWith(
      quotaExceeded: true,
      quotaWarningTick: state.quotaWarningTick + 1,
      lastSyncMessageReason: () => SyncMessageReason.quota,
    );
    unawaited(_persistQuotaExceeded(true));
  }

  static String _capsKey(String url) =>
      url.trim().replaceAll(RegExp(r'/+$'), '');

  void _rememberServerCaps(String serverUrl, ServerCaps? caps) {
    // Anche null si registra: caps note-assenti, non ignote.
    _capsByUrl[_capsKey(serverUrl)] = caps;
  }

  /// `expires_at` della login è in SECONDI Unix (come `exp` di un JWT), mentre
  /// tutti i timestamp di sync sono in millisecondi. Restituisce la scadenza in
  /// millisecondi, o null se il valore non è utilizzabile. Un numero già in
  /// millisecondi (>= 1e11, che in secondi sarebbe oltre l'anno 5138) non viene
  /// moltiplicato.
  static int? tokenExpiryMillis(int rawExpiresAt) {
    if (rawExpiresAt <= 0) return null;
    return rawExpiresAt >= 100000000000 ? rawExpiresAt : rawExpiresAt * 1000;
  }

  Future<void> _saveTokenExpiry(int rawExpiresAt) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final ms = tokenExpiryMillis(rawExpiresAt);
      if (ms == null) {
        await prefs.remove(_prefTokenExpiresAt);
      } else {
        await prefs.setInt(_prefTokenExpiresAt, ms);
      }
    } catch (_) {
      // Best effort: senza scadenza nota si cade nel comportamento di prima.
    }
  }

  Future<void> _clearTokenExpiry() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefTokenExpiresAt);
    } catch (_) {}
  }

  /// Cancella le credenziali locali e la scadenza memorizzata.
  /// Chiude SOLO la sessione backend: un bundle WebDAV inattivo non
  /// sparisce per logout/401 backend (e il connect WebDAV chiude il
  /// backend senza cancellare il bundle appena scelto).
  Future<void> _clearAuthCredentials() async {
    await _secureStorage.clearAuth(includeWebDav: false);
    await _clearTokenExpiry();
  }

  /// Registra l'identità dell'account che sta per essere dimenticato, PRIMA
  /// che `clearAuth` cancelli userId e sessione. Serve a distinguere un
  /// logout (le note restano e appartengono ancora a quell'account) da una
  /// libreria legacy senza proprietario: senza questa traccia il login
  /// successivo potrebbe adottare le note sotto un account diverso.
  Future<void> _stampCurrentAccountIdentity() async {
    try {
      final session = await _secureStorage.getSession();
      if (session == null ||
          session.userId.isEmpty ||
          session.serverUrl.isEmpty) {
        return;
      }
      await _syncMetaDao.setAccountIdentity(
        _accountIdentity(session.serverUrl, session.userId),
      );
    } catch (_) {
      // Best effort: non deve impedire logout o 401.
    }
  }

  /// Chiude la sessione [generation] per un 401 o per un account bloccato.
  /// Incrementa la generazione PRIMA di cancellare, così ogni altra risposta
  /// in volo della stessa sessione viene scartata; se nel frattempo è partito
  /// un login nuovo, non ne cancella le credenziali.
  Future<void> _endSession(int generation) async {
    if (generation != _sessionGeneration) return;
    final endedGeneration = ++_sessionGeneration;
    // Stessa finestra di switch: nessun trigger con vecchie
    // credenziali sotto la nuova generazione mentre si cancella.
    final transition = _inTransition ? null : _beginTransition();
    try {
      _clearFullResyncGate(resetDeletionWindow: true);
      _ref.read(settingsProvider.notifier).discardPendingPush();
      await _withSessionWriteLock(() async {
        if (_sessionGeneration != endedGeneration) return;
        await _stampCurrentAccountIdentity();
        await _clearAuthCredentials();
      });
      if (_sessionGeneration == endedGeneration) {
        _stopConnectivityWatchdog();
        _ref.read(attachmentTransferServiceProvider).invalidate();
        await SessionStateService.clear();
        // Sessione chiusa (401/blocco): la quota della sessione morta
        // non deve restare come avviso fantasma né riemergere al
        // riavvio dal flag persistito.
        if (mounted) {
          final quotaMessage =
              state.lastSyncMessageReason == SyncMessageReason.quota;
          state = state.copyWith(
            quotaExceeded: false,
            lastSyncMessageKind: () =>
                quotaMessage ? null : state.lastSyncMessageKind,
            lastSyncMessageReason: () =>
                quotaMessage ? null : state.lastSyncMessageReason,
          );
        }
        await _persistQuotaExceeded(false);
      }
    } finally {
      if (transition != null) _endTransition(transition, drain: false);
    }
  }

  /// Vero se, secondo l'orologio LOCALE, il token è scaduto o sta per
  /// scadere. Scadenza ignota => falso.
  Future<bool> _tokenLooksExpired() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final expiry = prefs.getInt(_prefTokenExpiresAt);
      if (expiry == null) return false;
      return DateTime.now().millisecondsSinceEpoch >=
          expiry - _tokenExpirySkewMs;
    } catch (_) {
      return false;
    }
  }

  /// Esegue il refresh una sola volta per sessione/generazione. Se più
  /// richieste ricevono 401 insieme, la seconda attende lo stesso future
  /// invece di consumare due volte il refresh token (la rotazione è monouso).
  Future<_RefreshOutcome> _refreshSession(int generation) {
    final existing = _refreshInFlight;
    if (existing != null && _refreshGeneration == generation) {
      return existing;
    }
    final future = _doRefresh(generation);
    _refreshGeneration = generation;
    _refreshInFlight = future;
    future.whenComplete(() {
      if (identical(_refreshInFlight, future)) {
        _refreshInFlight = null;
        _refreshGeneration = null;
      }
    });
    return future;
  }

  Future<_RefreshOutcome> _doRefresh(int generation) async {
    if (!_isCurrentSession(generation)) return _RefreshOutcome.invalid;
    final serverUrl = state.serverUrl;
    final session = await _secureStorage.getSession();
    final refreshToken = session?.refreshToken;
    if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
      return _RefreshOutcome.invalid;
    }
    if (refreshToken == null ||
        refreshToken.isEmpty ||
        serverUrl.isEmpty ||
        session == null ||
        _normalizedServerUrl(session.serverUrl) !=
            _normalizedServerUrl(serverUrl)) {
      return _RefreshOutcome.invalid;
    }

    try {
      // Destinazione = server della SESSIONE, non lo stato in RAM (SEC-03).
      final response = await _apiService.refresh(
        baseUrl: session.serverUrl,
        refreshToken: refreshToken,
      );
      if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
        return _RefreshOutcome.invalid;
      }
      // SEC-04: il refresh deve restituire la STESSA identità. Un server
      // difettoso/compromesso che rispondesse con i token di un altro
      // account contaminerebbe i due archivi senza il reset di cambio
      // account: si tratta come refresh invalido e non si salva nulla.
      if (response.userId.isEmpty || response.userId != session.userId) {
        return _RefreshOutcome.invalid;
      }
      final applied = await _withSessionWriteLock(() async {
        if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
          return false;
        }
        // Una sola scrittura atomica: token, refresh e URL restano sempre
        // abbinati. Il refresh vecchio è già stato consumato dal server.
        // Lo username si aggiorna solo a parità di userId (verificata sopra).
        await _secureStorage.saveSession(
          StoredSession(
            token: response.token,
            refreshToken: response.refreshToken,
            serverUrl: session.serverUrl,
            username: response.username.isNotEmpty
                ? response.username
                : session.username,
            userId: session.userId,
          ),
        );
        await _saveTokenExpiry(response.expiresAt);
        return true;
      });
      return applied ? _RefreshOutcome.success : _RefreshOutcome.invalid;
    } on SyncApiException catch (e) {
      if (!_isCurrentSession(generation)) return _RefreshOutcome.invalid;
      if (e.statusCode == 401 || e.code == 'invalid_grant') {
        return _RefreshOutcome.invalid;
      }
      if (_isAccountBlocked(e)) return _RefreshOutcome.blocked;
      return _RefreshOutcome.unavailable;
    } catch (_) {
      return _RefreshOutcome.unavailable;
    }
  }

  /// Esegue una richiesta autenticata e, su 401, rinnova la sessione una volta
  /// e riprova. Un refresh rifiutato o un account bloccato lasciano al
  /// chiamante il compito di chiudere la sessione; un errore di rete/5xx non
  /// cancella le credenziali.
  Future<T> _authorizedRequest<T>(
    Future<T> Function(String token) request, {
    required String expectedServerUrl,
  }) async {
    final generation = _sessionGeneration;
    // SEC-03: il binding token↔server è imposto QUI, nel punto centrale in
    // cui il token viene rilasciato, non affidato alla UI o ai chiamanti.
    // Se la destinazione dichiarata dal chiamante non è il server della
    // sessione salvata, nessuna richiesta parte (401 locale).
    Future<String?> boundToken() async {
      final session = await _secureStorage.getSession();
      if (!_isCurrentSession(generation) ||
          session == null ||
          !session.isUsable ||
          session.token.isEmpty ||
          _normalizedServerUrl(session.serverUrl) !=
              _normalizedServerUrl(expectedServerUrl)) {
        return null;
      }
      return session.token;
    }

    final token = await boundToken();
    if (token == null) {
      throw const SyncApiException(
        'Sessione scaduta o non autorizzata',
        401,
        [],
        'invalid_token',
      );
    }

    try {
      return await request(token);
    } on SyncApiException catch (e) {
      if (e.statusCode != 401) rethrow;
      final outcome = await _refreshSession(generation);
      if (!_isCurrentSession(generation)) rethrow;
      switch (outcome) {
        case _RefreshOutcome.success:
          // Anche il token rinnovato viene rilasciato solo se la sessione
          // aggiornata appartiene ancora allo stesso server.
          final nextToken = await boundToken();
          if (nextToken == null) rethrow;
          return await request(nextToken);
        case _RefreshOutcome.blocked:
          throw const SyncApiException(
            'Account bloccato dall\'amministratore. Contatta l\'assistenza.',
            403,
            [],
            'account_blocked',
          );
        case _RefreshOutcome.invalid:
          rethrow;
        case _RefreshOutcome.unavailable:
          throw const SyncApiException(
            'Impossibile rinnovare la sessione: server non raggiungibile',
            503,
            [],
            'refresh_unavailable',
          );
      }
    }
  }

  /// Prima di un upload grosso con un token che sembra scaduto, verifica il
  /// token con una richiesta leggera (GET impostazioni) invece di spedire
  /// megabyte per ricevere un 401. Un 401 viene rilanciato (è la sessione
  /// scaduta, gestita dal chiamante); se il server risponde bene l'orologio del
  /// dispositivo è sfasato e si prosegue; ogni altro errore (rete) non decide
  /// nulla: si procede con la sync normale, che ha già i suoi ritentativi.
  Future<void> _verifyTokenBeforeLargeUpload(List<NoteRow> dirtyNotes) async {
    var chars = 0;
    for (final n in dirtyNotes) {
      chars += n.content.length;
    }
    if (chars < _largeUploadChars || !await _tokenLooksExpired()) return;
    final serverUrl = state.serverUrl;
    try {
      await _authorizedRequest(
        expectedServerUrl: serverUrl,
        (token) => _withNetworkRetry(
          () => _apiService.getUserSettings(baseUrl: serverUrl, token: token),
        ),
      );
      // Il token è valido: l'orologio locale è sbagliato. Non si ripete il controllo.
      await _clearTokenExpiry();
    } on SyncApiException catch (e) {
      if (e.statusCode == 401 || _isAccountBlocked(e)) rethrow;
    } catch (_) {}
  }

  @override
  void dispose() {
    _settingsGatewayRegistry?.unregister(this);
    _noteMutationEvents?.removeListener(_onNoteMutationCommitted);
    final bridge = _attachmentBridge;
    if (bridge != null) {
      bridge.authorized = null;
      bridge.canTransfer = null;
      bridge.transferBlockedOnlyByUnknownCaps = null;
      bridge.localNetworkGate = null;
      bridge.allowHttpOutsideLocalAllowlist = null;
      bridge.onUploaded = null;
      bridge.onQuotaExceeded = null;
      bridge.isWebDavTransport = null;
      bridge.webdavUpload = null;
      bridge.webdavDownload = null;
    }
    _attachmentsDebounceTimer?.cancel();
    _inactivityTimer?.cancel();
    _noteSwitchDebounceTimer?.cancel();
    _folderStructureDebounceTimer?.cancel();
    _orderingDebounceTimer?.cancel();
    _noteMutationDebounceTimer?.cancel();
    _connectivityTimer?.cancel();
    super.dispose();
  }

  /// Init best-effort totale: NON lancia mai. Ogni sorgente (prefs,
  /// sessione backend, URL/username legacy, bundle WebDAV, identità)
  /// è letta separatamente: su Linux senza Secret Service, ad esempio,
  /// `getSession` può lanciare mentre il collegamento WebDAV
  /// memory-only deve restare raggiungibile da disconnessi. Un
  /// fallimento degrada a "disconnesso ricollegabile", mai a un
  /// `initialized` in errore che bloccherebbe login/connect/logout.
  Future<void> _init() async {
    try {
      await _initBestEffort();
    } catch (_) {
      // Rete di sicurezza finale: le letture sotto sono già
      // best-effort singolarmente; qualunque altro errore lascia lo
      // stato com'è (di default: disconnesso) invece di propagare.
    }
  }

  Future<void> _initBestEffort() async {
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (_) {
      prefs = null;
    }
    T prefOr<T>(T Function(SharedPreferences prefs) read, T fallback) {
      final current = prefs;
      if (current == null) return fallback;
      try {
        return read(current);
      } catch (_) {
        return fallback;
      }
    }

    final launchSync = prefOr((p) => p.getBool(_prefLaunchSync), null) ?? true;
    final lifecycleSync =
        prefOr((p) => p.getBool(_prefLifecycleSync), null) ?? true;
    final noteSwitchSync =
        prefOr((p) => p.getBool(_prefNoteSwitchSync), null) ?? true;
    final inactivitySync =
        prefOr((p) => p.getBool(_prefInactivitySync), null) ?? false;
    final inactivitySeconds =
        prefOr((p) => p.getInt(_prefInactivitySeconds), null) ?? 30;
    final orderingSync =
        prefOr((p) => p.getBool(_prefSyncOrdering), null) ?? true;
    // Default restrizione attiva: assenza o valore illeggibile =
    // attiva, mai un opt-in ereditato da dati corrotti. La vecchia
    // pref del blocco nomi NON viene letta (vedi AppConstants): il
    // consenso al solo http verso nomi privati non eredita il
    // pubblico, va ridato sullo switch nuovo.
    final restrictHttpToLocalNetwork =
        prefOr((p) => p.getBool(_prefRestrictHttpToLocalNetwork), null) ?? true;
    final persistedQuotaExceeded =
        prefOr((p) => p.getBool(_prefQuotaExceeded), null) ?? false;
    _orderingVersion = prefOr((p) => p.getInt(_prefOrderingVersion), null) ?? 0;
    _orderingSnapshot =
        prefOr((p) => p.getString(_prefOrderingSnapshot), null) ??
        _emptyOrderingJson;

    final lastSyncMillis = prefOr((p) => p.getInt(_prefLastSyncTime), null);
    final lastSyncTime = lastSyncMillis != null
        ? DateTime.fromMillisecondsSinceEpoch(lastSyncMillis)
        : null;
    final savedOnline = prefOr((p) => p.getBool(_prefLastOnline), null);

    // La sessione è un UNICO record: token, URL e userId provengono dalla
    // stessa scrittura atomica. Se manca anche uno solo dei campi la sessione
    // non è utilizzabile (evita di mandare un token al server sbagliato).
    // Letture separate: un errore su una non deve nascondere le altre
    // (es. bundle WebDAV leggibile con sessione backend illeggibile).
    StoredSession? savedSession;
    try {
      savedSession = await _secureStorage.getSession();
    } catch (_) {
      savedSession = null;
    }
    var savedServerUrl = savedSession?.serverUrl ?? '';
    if (savedSession == null) {
      try {
        savedServerUrl = await _secureStorage.getServerUrl() ?? '';
      } catch (_) {
        savedServerUrl = '';
      }
    }
    var savedUsername = savedSession?.username;
    if (savedSession == null) {
      try {
        savedUsername = await _secureStorage.getUsername();
      } catch (_) {
        savedUsername = null;
      }
    }
    StoredWebDavCredentials? savedWebDav;
    try {
      savedWebDav = await _secureStorage.getWebDavCredentials();
    } catch (_) {
      savedWebDav = null;
    }
    // Best effort separati: se il trasporto non è leggibile si ricade
    // sulla regola storica (backend, o WebDAV se è l'unico bundle
    // presente); se l'identità non è leggibile, [identityReadable]
    // resta falso e la guardia sotto lascia tutto disconnesso.
    String? persistedTransport;
    try {
      persistedTransport = await _syncMetaDao.getMetaValue(_transportMetaKey);
    } catch (_) {
      persistedTransport = null;
    }
    String? accountIdentity;
    var identityReadable = true;
    try {
      accountIdentity = await _syncMetaDao.getAccountIdentity();
    } catch (_) {
      accountIdentity = null;
      identityReadable = false;
    }

    if (!mounted) return;

    final hasToken = savedSession != null && savedSession.isUsable;
    var hasWebDav = savedWebDav != null && savedWebDav.isUsable;
    // Cleanup bundle residuo (sicurezza): trasporto persistito
    // backend + identità registrata backend COERENTE con la sessione
    // backend presente + bundle WebDAV ancora presente = rimozione
    // del bundle inattivo fallita durante il login backend; si
    // ritenta qui, best-effort. La coerenza con la sessione è ciò
    // che distingue il residuo da un crash a metà connect WebDAV:
    // lì la sessione backend è già stata chiusa prima di salvare il
    // bundle, quindi il bundle va conservato per il ricollegamento.
    // Senza sessione coerente le due situazioni sono
    // indistinguibili e non si cancella nulla.
    if (persistedTransport == 'backend' &&
        identityReadable &&
        accountIdentity != null &&
        savedWebDav != null &&
        hasToken &&
        accountIdentity ==
            _accountIdentity(savedSession.serverUrl, savedSession.userId)) {
      try {
        await _secureStorage.clearWebDavCredentials();
        savedWebDav = null;
        hasWebDav = false;
      } catch (_) {
        // Resta inattivo: trasporto persistito e guardia identità
        // impediscono comunque di usarlo; si ritenta al prossimo avvio.
      }
      if (!mounted) return;
    }
    // Entrambi i bundle possono coesistere (cambio trasporto mai
    // completato, credenziali solo-in-memoria perse): vince il trasporto
    // persistito, mai un merge silenzioso né uno switch automatico
    // verso l'altro bundle. Senza scelta persistita (installazioni
    // precedenti a WebDAV) il backend resta il default storico.
    final transport = switch (persistedTransport) {
      'webdav' => SyncTransport.webdav,
      'backend' => SyncTransport.backend,
      _ =>
        hasWebDav && !hasToken ? SyncTransport.webdav : SyncTransport.backend,
    };
    final isWebDav = transport == SyncTransport.webdav;
    // Identità attiva coerente con la libreria locale: un bundle del
    // trasporto persistito ma con identità diversa da quella registrata
    // (cambio trasporto interrotto a metà, bundle inattivo riemerso)
    // NON viene usato né sincronizzato in automatico: resta
    // disconnesso finché l'utente ricollega con le guardie di switch.
    // Backend legacy senza identità registrata: comportamento storico.
    // WebDAV senza identità: adottabile solo con libreria vuota/fresca
    // (crash tra salvataggio bundle e registrazione identità).
    var identityMismatch = !identityReadable;
    if (isWebDav && hasWebDav) {
      final activeIdentity = _webDavIdentity(savedWebDav!);
      if (accountIdentity != null && accountIdentity != activeIdentity) {
        identityMismatch = true;
      } else if (accountIdentity == null && identityReadable) {
        bool adoptable;
        try {
          final hasLocalData =
              await _notesDao.hasAny() ||
              await _foldersDao.hasAny() ||
              (await _attachmentsDao.getAllActive()).isNotEmpty;
          adoptable =
              !hasLocalData || await _syncMetaDao.hasFreshLibraryMarker();
        } catch (_) {
          // Dati locali non verificabili: fail-closed, disconnesso
          // ricollegabile invece di adottare alla cieca.
          adoptable = false;
        }
        if (!adoptable) {
          identityMismatch = true;
        } else {
          try {
            await _syncMetaDao.setAccountIdentity(activeIdentity);
          } catch (_) {}
        }
      }
    } else if (!isWebDav && hasToken && accountIdentity != null) {
      final activeIdentity = _accountIdentity(
        savedSession.serverUrl,
        savedSession.userId,
      );
      if (accountIdentity != activeIdentity) identityMismatch = true;
    }
    if (!mounted) return;
    final isConnected = (isWebDav ? hasWebDav : hasToken) && !identityMismatch;
    // Quota persistita valida solo per la sessione connessa che l'ha
    // prodotta: da disconnessi o con identità in mismatch è un avviso
    // fantasma di una sessione morta, si azzera anche su disco.
    final quotaExceeded = persistedQuotaExceeded && isConnected;
    if (persistedQuotaExceeded && !isConnected && prefs != null) {
      try {
        await prefs.setBool(_prefQuotaExceeded, false);
      } catch (_) {}
      if (!mounted) return;
    }

    var quotaKnown = true;
    var quotaUsed = 0;
    var quotaTotal = 0;
    var quotaUsageKnown = true;
    var quotaTotalKnown = true;
    int? quotaAvailable;
    if (isWebDav) {
      quotaKnown = false;
      quotaUsageKnown = false;
      quotaTotalKnown = false;
    }
    if (isWebDav && isConnected) {
      _activeWebDavIdentity = _webDavIdentity(savedWebDav!);
      try {
        final webDavState = await WebDavStateStore.forCredentials(
          savedWebDav,
          dao: _syncMetaDao,
        ).load();
        final caps = webDavState.capabilities;
        quotaKnown = caps?.quotaKnown ?? false;
        quotaUsageKnown = caps?.quotaUsedBytes != null;
        quotaUsed = caps?.quotaUsedBytes ?? 0;
        quotaAvailable = caps?.quotaAvailableBytes;
        // Totale solo se uso E disponibile sono dichiarati: un solo
        // valore noto non diventa 0/totale né uso/uso.
        quotaTotalKnown = quotaUsageKnown && quotaAvailable != null;
        quotaTotal = quotaTotalKnown
            ? _saturatingQuotaTotal(quotaUsed, quotaAvailable)
            : 0;
      } catch (_) {
        quotaKnown = false;
        quotaUsageKnown = false;
        quotaTotalKnown = false;
        quotaAvailable = null;
      }
    }

    // All'avvio non far lampeggiare l'indicatore giallo se l'ultima sessione
    // era Online: il check di raggiungibilità parte subito dopo e correggerà
    // lo stato se il server non risponde. Senza un valore salvato (primo
    // avvio della 1.0.3) si parte ottimisticamente Online quando c'è una
    // sessione, esattamente come dopo una login riuscita.
    final initialOnline = isConnected ? (savedOnline ?? true) : false;
    _lastPersistedOnline = initialOnline;

    if (!mounted) return;
    state = state.copyWith(
      syncOnAppLaunch: launchSync,
      syncOnAppLifecycle: lifecycleSync,
      syncOnNoteSwitch: noteSwitchSync,
      syncOnInactivity: inactivitySync,
      inactivitySeconds: inactivitySeconds.clamp(10, 300),
      syncOrdering: orderingSync,
      // Toggle già fatto durante l'init: vince lo stato corrente
      // (e la pref che il setter ha persistito), non la lettura
      // stantia di inizio init.
      restrictHttpToLocalNetwork: _restrictHttpToggled
          ? state.restrictHttpToLocalNetwork
          : restrictHttpToLocalNetwork,
      quotaExceeded: quotaExceeded,
      transport: transport,
      // serverUrl è solo backend: sul WebDAV un URL backend residuo
      // contaminerebbe identità/avviso LAN nella UI.
      serverUrl: isWebDav ? '' : savedServerUrl,
      username: () => isWebDav ? savedWebDav?.username : savedUsername,
      webdavFolder: () => isWebDav ? savedWebDav?.folder : null,
      webdavHost: () => isWebDav && savedWebDav != null
          ? Uri.tryParse(savedWebDav.url)?.host
          : null,
      // Connessione esistente: l'avviso non cifrato vale sempre,
      // anche se la restrizione è stata riattivata dopo il
      // collegamento (allowHttpOutsideLocalAllowlist qui classifica
      // solo l'avviso; la rete resta fermata dal gate finché la
      // restrizione è attiva).
      webdavIsUnencryptedHttp:
          isWebDav &&
          savedWebDav != null &&
          isUnencryptedHttpServerUrl(
            savedWebDav.url,
            allowHttpOutsideLocalAllowlist: true,
          ),
      webdavErrorKind: () => null,
      webdavConnectError: () => identityMismatch && isWebDav
          ? WebDavConnectError.accountSwitchConfirmationRequired
          : null,
      isAuthenticated: isConnected,
      isOnline: initialOnline,
      quotaKnown: quotaKnown,
      storageUsageBytes: quotaUsed,
      storageQuotaBytes: quotaTotal,
      quotaUsageKnown: quotaUsageKnown,
      quotaTotalKnown: quotaTotalKnown,
      storageAvailableBytes: () => quotaAvailable,
      lastSyncMessageKind: () => quotaExceeded ? SyncMessageKind.warning : null,
      lastSyncMessageReason: () =>
          quotaExceeded ? SyncMessageReason.quota : null,
      lastSyncTime: () => lastSyncTime,
    );

    // Controllo di raggiungibilità iniziale (se connessi): NON si attende.
    // Prima `await checkConnection()` poteva durare fino a 15 s su rete morta
    // (3 tentativi da 4 s + 2 pause da 1,5 s) e ritardava di altrettanto
    // watchdog, impostazioni e sync, che non lo leggono nemmeno: l'esito serve
    // solo all'indicatore online/offline (vedi [_reachabilityMark]).
    if (isConnected && mounted) {
      unawaited(
        PerfMarks.timeAsync(
          'sync.health',
          () => checkConnection(manual: false),
        ),
      );
    }

    if (isConnected) {
      _startConnectivityWatchdog();
    }

    // If connected and launch sync enabled, trigger sync & fetch remote
    // settings (impostazioni aspetto: solo backend, design §1).
    if (isConnected && launchSync && mounted) {
      // Defer slightly to let UI settle
      unawaited(
        Future.delayed(const Duration(milliseconds: 500), () {
          if (!mounted) return;
          if (!state.isWebDav) {
            unawaited(
              PerfMarks.timeAsync('sync.settings', fetchRemoteUserSettings),
            );
          }
          unawaited(
            PerfMarks.timeAsync(
              'sync.initial',
              () => triggerSync(manual: false),
            ),
          );
        }),
      );
    }
  }

  /// Starts (or restarts) the periodic background connectivity check that
  /// keeps the online/offline indicator reactive even without an explicit
  /// sync trigger. Safe to call multiple times; it cancels any previous
  /// timer first to avoid leaking duplicate periodic timers.
  void _startConnectivityWatchdog() {
    _connectivityTimer?.cancel();
    // WebDAV: PROPFIND leggero a intervallo lungo, non ping ogni 25 s
    // sul server dell'utente (design §3).
    final interval = state.isWebDav
        ? const Duration(minutes: 2)
        : _connectivityPollInterval;
    _connectivityTimer = Timer.periodic(interval, (_) {
      if (!mounted || state.isSyncing) return;
      if (!state.isAuthenticated) {
        _connectivityTimer?.cancel();
        return;
      }
      unawaited(checkConnection(manual: false));
    });
  }

  void _stopConnectivityWatchdog() {
    _connectivityTimer?.cancel();
    _connectivityTimer = null;
  }

  @visibleForTesting
  bool get hasConnectivityWatchdog => _connectivityTimer != null;

  /// L'account è stato bloccato dall'amministratore. Il server risponde 403
  /// con un codice stabile: non va confuso con un 401 (sessione scaduta) né
  /// con un 429 (rate limit temporaneo).
  bool _isAccountBlocked(Object error) =>
      error is SyncApiException &&
      error.statusCode == 403 &&
      error.code == 'account_blocked';

  /// Gestisce un errore di una richiesta autenticata: chiude la sessione su
  /// 401/account bloccato, altrimenti aggiorna solo lo stato di
  /// raggiungibilità. Con [mark], un fallimento "vecchio" (qualcosa è
  /// riuscito nel frattempo) non riporta Offline. Restituisce false se la
  /// sessione è cambiata durante la richiesta.
  Future<bool> _handleRequestError(
    Object error,
    int generation,
    String serverUrl, {
    _ReachabilityMark? mark,
  }) async {
    if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
      return false;
    }
    if (error is SyncApiException && error.statusCode == 401) {
      final reason = error.message;
      state = state.copyWith(
        isAuthenticated: false,
        lastError: () => reason,
        lastSyncMessage: () => null,
        lastSyncMessageKind: () => SyncMessageKind.error,
        lastSyncMessageReason: () => SyncMessageReason.auth,
      );
      await _endSession(generation);
      return true;
    }
    if (error is SyncApiException && _isAccountBlocked(error)) {
      state = state.copyWith(
        isAuthenticated: false,
        lastError: () => error.message,
        lastSyncMessage: () => null,
        lastSyncMessageKind: () => SyncMessageKind.error,
        lastSyncMessageReason: () => SyncMessageReason.accountBlocked,
      );
      await _endSession(generation);
      return true;
    }
    // Errori locali tipizzati (URL invalido, restrizione http, gate
    // LAN): motivo in card, mai mascherati da errore
    // server/irraggiungibile. Il rifiuto insecure a metà giro
    // (restrizione riattivata) è httpBlockedBySetting, non URL
    // invalido.
    final localReason = error is LocalNetworkPermissionDeniedException
        ? SyncMessageReason.localNetworkPermission
        : error is SyncApiException &&
              error.code == SyncApiException.httpBlockedBySettingCode
        ? SyncMessageReason.httpBlockedBySetting
        : error is SyncApiException &&
              error.code == SyncApiException.invalidServerUrlCode
        ? SyncMessageReason.invalidUrl
        : null;
    if (localReason != null) {
      state = state.copyWith(
        isOnline: false,
        lastError: () => error is SyncApiException
            ? error.message
            : _apiService.localNetworkPermissionMessage,
        lastSyncMessage: () => null,
        lastSyncMessageKind: () => SyncMessageKind.error,
        lastSyncMessageReason: () => localReason,
      );
      _rememberOnline(false);
      return true;
    }
    if (mark == null || !_reachedServerSince(mark)) {
      final nextOnline = _serverRespondedTo(error);
      state = state.copyWith(isOnline: nextOnline);
      _rememberOnline(nextOnline);
    }
    return true;
  }

  /// True when the error represents a connectivity/timeout problem (as
  /// opposed to an authenticated/HTTP-level error), and therefore eligible
  /// for the automatic retry mechanism.
  bool _isTransientNetworkError(Object error) {
    if (error is SyncApiException) {
      // A SyncApiException with no status code means the request never
      // reached / completed against the server in a way that produced an
      // HTTP response (e.g. wrapped timeout), so treat it as transient.
      // 503 (server occupato) e 429 (rate limit) sono transitori; per il
      // secondo `_retryDelayFor` rispetta Retry-After.
      return error.statusCode == null ||
          error.statusCode == 503 ||
          error.statusCode == 429;
    }
    // Anything else (SocketException, TimeoutException, http.ClientException,
    // etc.) reaching this point means the request itself failed at the
    // transport level.
    return true;
  }

  /// Vero se il server ha prodotto una risposta HTTP, anche se di errore.
  /// Serve a distinguere "server irraggiungibile" da "server raggiunto ma in
  /// errore": il 400 locale di `_cleanUrl` (URL non valido o
  /// restrizione http attiva, code dedicati) non è una risposta; un
  /// vero 400 del server sì.
  bool _serverRespondedTo(Object error) {
    if (error is SyncApiException) {
      if (error.code == SyncApiException.invalidServerUrlCode ||
          error.code == SyncApiException.httpBlockedBySettingCode) {
        return false;
      }
      return error.statusCode != null;
    }
    return error is FormatException;
  }

  /// Errori ritentabili del login: trasporto/timeout e risposte transitorie.
  /// Credenziali errate, URL non valido, richiesta rifiutata o risposta
  /// malformata non devono essere ritentati.
  bool _isRetryableLoginError(Object error) {
    if (error is SyncApiException) {
      final status = error.statusCode;
      if (status == null) return true;
      return status == 408 ||
          status == 425 ||
          status == 429 ||
          status == 500 ||
          status == 503 ||
          status == 504;
    }
    return error is! FormatException;
  }

  /// Attesa prima del tentativo successivo: [_retryDelay] raddoppiato a ogni
  /// tentativo, con jitter ±25% (evita che molti client riprovino insieme),
  /// limitato a [_retryMaxDelay]. Se il server ha indicato `Retry-After` non si
  /// riprova prima.
  @visibleForTesting
  Duration retryDelayFor(int attempt, Object error) =>
      _retryDelayFor(attempt, error);

  Duration _retryDelayFor(int attempt, Object error) {
    final exponential = _retryDelay.inMilliseconds * (1 << (attempt - 1));
    final jitter = 0.75 + _random.nextDouble() * 0.5;
    var delay = Duration(milliseconds: (exponential * jitter).round());
    if (delay > _retryMaxDelay) delay = _retryMaxDelay;
    if (error is SyncApiException) {
      final hint = error.retryAfter;
      if (hint != null && hint > delay) delay = hint;
    }
    return delay;
  }

  /// Runs [action] with up to [_maxRetryAttempts] sequential attempts. Only
  /// retries transient connection/timeout style failures; anything else (e.g.
  /// a 401) is rethrown immediately without retry.
  ///
  /// L'attesa fra i tentativi è un backoff esponenziale con jitter (vedi
  /// [_retryDelayFor]) e rispetta `Retry-After` di un 503. La somma delle attese
  /// non supera [_retryBudget]: se la prossima non ci sta, si rinuncia subito.
  Future<T> _withNetworkRetry<T>(Future<T> Function() action) async {
    Object lastError = const SyncApiException(
      'Errore di connessione sconosciuto',
    );
    var waited = Duration.zero;

    for (int attempt = 1; attempt <= _maxRetryAttempts; attempt++) {
      try {
        return await action();
      } catch (e) {
        lastError = e;
        final isLastAttempt = attempt == _maxRetryAttempts;
        if (!_isTransientNetworkError(e) || isLastAttempt) {
          rethrow;
        }
        final delay = _retryDelayFor(attempt, e);
        if (waited + delay > _retryBudget) {
          rethrow;
        }
        waited += delay;
        await _retryWait(delay);
      }
    }

    // Unreachable in practice (loop either returns or rethrows), but keeps
    // the analyzer happy about a guaranteed return/throw.
    throw lastError;
  }

  /// Login interattivo con budget complessivo di [_loginBudget]. Ritenta solo
  /// gli errori transitori, usando il tempo residuo come timeout del singolo
  /// tentativo: superato il budget il pulsante torna attivo e l'errore è
  /// visibile.
  Future<LoginResponseDto> _loginWithRetry({
    required String serverUrl,
    required String username,
    required String password,
  }) async {
    final deadline = DateTime.now().add(loginBudget);
    Object lastError = const SyncApiException(
      'Errore di connessione sconosciuto',
    );

    for (var attempt = 1; attempt <= _maxRetryAttempts; attempt++) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) break;

      try {
        return await _apiService
            .login(baseUrl: serverUrl, username: username, password: password)
            .timeout(remaining);
      } catch (e) {
        lastError = e;
        if (!_isRetryableLoginError(e) || attempt == _maxRetryAttempts) {
          rethrow;
        }
        final delay = _retryDelayFor(attempt, e);
        if (deadline.difference(DateTime.now()) <= delay) {
          rethrow;
        }
        await _retryWait(delay);
      }
    }

    throw lastError;
  }

  /// Pings the server health endpoint, retrying up to [_maxRetryAttempts]
  /// times (with a short delay in between) before concluding the server is
  /// genuinely unreachable. Updates [SyncConfig.isOnline] reactively so the
  /// status indicator in the UI reflects the real connection state
  /// immediately, without requiring an app restart.

  // --- Trasporto WebDAV: identità, persistenza, blob ----------------------

  /// Identità anti-mescolamento WebDAV: URL canonico + username +
  /// cartella (design §9; la cartella inclusa rende il cambio cartella
  /// un cambio identità esplicito, mai un merge silenzioso).
  static String _webDavIdentity(StoredWebDavCredentials credentials) =>
      'webdav:${jsonEncode([credentials.identityKey, credentials.folder])}';

  Future<void> _persistTransport(SyncTransport transport) async {
    try {
      await _syncMetaDao.setMetaValue(_transportMetaKey, transport.name);
    } catch (_) {
      // Best effort: senza persistenza vince il bundle presente.
    }
  }

  Future<String> _webDavDeviceId() async {
    final existing = await _syncMetaDao.getMetaValue(_webDavDeviceIdMetaKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final id = _uuid.v4();
    await _syncMetaDao.setMetaValue(_webDavDeviceIdMetaKey, id);
    return id;
  }

  WebDavClient _makeWebDavClient(StoredWebDavCredentials credentials) =>
      makeWebDavClient(
        url: credentials.url,
        // Callback live, non bool catturato: riattivare la restrizione a
        // metà giro/trasferimento/watchdog ferma le nuove richieste
        // in chiaro del client già costruito (come backend/blob).
        allowHttpOutsideLocalAllowlist: () => !state.restrictHttpToLocalNetwork,
        username: credentials.username,
        password: credentials.appPassword,
        httpClientFactory: _webDavHttpClientFactory,
      );

  WebDavTransferFailure _mapWebDavTransferFailure(WebDavException e) {
    return switch (e.kind) {
      WebDavErrorKind.authentication ||
      WebDavErrorKind.forbidden => const WebDavTransferFailure(
        TransferError.network,
        authentication: true,
      ),
      WebDavErrorKind.quotaExceeded => const WebDavTransferFailure(
        TransferError.quota,
        quota: true,
      ),
      WebDavErrorKind.tooLarge => const WebDavTransferFailure(
        TransferError.rejected,
        permanent: true,
      ),
      WebDavErrorKind.notFound => const WebDavTransferFailure(
        TransferError.missingOnServer,
        permanent: true,
      ),
      WebDavErrorKind.checksumMismatch || WebDavErrorKind.validation =>
        const WebDavTransferFailure(TransferError.corrupted, permanent: true),
      _ => const WebDavTransferFailure(TransferError.network),
    };
  }

  Future<void> _webDavBlobUpload(
    AttachmentRow row,
    void Function(int done, int total) onProgress, {
    Future<void> Function()? beforeMove,
  }) => _webDavBlobTransfer(
    row,
    onProgress,
    upload: true,
    beforeMove: beforeMove,
  );

  Future<void> _webDavBlobDownload(
    AttachmentRow row,
    void Function(int done, int total) onProgress,
  ) => _webDavBlobTransfer(row, onProgress, upload: false);

  Future<void> _webDavBlobTransfer(
    AttachmentRow row,
    void Function(int done, int total) onProgress, {
    required bool upload,
    Future<void> Function()? beforeMove,
  }) async {
    final generation = _sessionGeneration;
    if (_inTransition || _webDavAuthBlocked) {
      throw const WebDavTransferFailure(
        TransferError.network,
        authentication: true,
      );
    }
    final credentials = await _secureStorage.getWebDavCredentials();
    if (credentials == null ||
        !credentials.isUsable ||
        !_isCurrentSession(generation) ||
        _inTransition ||
        _activeWebDavIdentity != _webDavIdentity(credentials) ||
        !state.isWebDav ||
        !state.isAuthenticated) {
      throw const WebDavTransferFailure(
        TransferError.network,
        authentication: true,
      );
    }
    // Costruzione dentro il try, come il giro: il blocco
    // restrizione tipizzato diventa TransferFailure di rete nel
    // catch sotto, non un'eccezione estranea alla pump.
    WebDavClient? client;
    try {
      client = _makeWebDavClient(credentials);
      final adapter = WebDavAttachmentAdapter(
        client: client,
        store: _ref.read(attachmentStoreProvider),
      );
      if (upload) {
        await adapter.upload(
          row,
          onProgress: onProgress,
          beforeMove: () async {
            // Switch durante l'upload: il MOVE non deve atterrare
            // sulla vecchia identità dopo il cambio sessione.
            bool sessionGone() =>
                !_isCurrentSession(generation) ||
                _inTransition ||
                _activeWebDavIdentity != _webDavIdentity(credentials) ||
                !state.isWebDav;
            if (sessionGone()) {
              throw const WebDavTransferFailure(
                TransferError.network,
                authentication: true,
              );
            }
            await beforeMove?.call();
            if (sessionGone()) {
              throw const WebDavTransferFailure(
                TransferError.network,
                authentication: true,
              );
            }
          },
        );
      } else {
        await adapter.download(row, onProgress: onProgress);
      }
      // Switch durante il trasferimento: il blob può essere arrivato
      // sulla vecchia identità, ma non deve risultare riuscito per la
      // nuova (markUploaded/onUploaded della pump).
      if (!_isCurrentSession(generation) ||
          _inTransition ||
          _activeWebDavIdentity != _webDavIdentity(credentials) ||
          !state.isWebDav) {
        throw const WebDavTransferFailure(
          TransferError.network,
          authentication: true,
        );
      }
    } on WebDavException catch (e) {
      if ((e.kind == WebDavErrorKind.authentication ||
              e.kind == WebDavErrorKind.forbidden) &&
          _isCurrentSession(generation)) {
        _webDavAuthBlocked = true;
        _stopConnectivityWatchdog();
        if (mounted) {
          state = state.copyWith(
            webdavErrorKind: () => e.kind,
            webdavConnectError: () => null,
            lastError: () => null,
            lastSyncMessage: () => null,
            lastSyncMessageKind: () => SyncMessageKind.error,
            lastSyncMessageReason: () => SyncMessageReason.auth,
          );
        }
      }
      throw _mapWebDavTransferFailure(e);
    } on WebDavConnectException {
      // Restrizione riattivata a metà trasferimento: nessuna
      // nuova richiesta in chiaro (guardia per-richiesta del
      // client); failure di rete non permanente, la pump riprova
      // solo col gate di nuovo superato.
      throw const WebDavTransferFailure(TransferError.network);
    } finally {
      client?.close();
    }
  }

  /// Watchdog leggero WebDAV: un solo PROPFIND Depth 0, nessun retry.
  /// Su 401/403 si ferma (credenziali conservate, niente martellamento).
  Future<bool> _checkWebDavConnection({required bool manual}) async {
    if (!state.isAuthenticated || _inTransition) return false;
    // Auth-blocked: automatico fermo; manuale ritenta ma azzera il
    // blocco solo dopo gate LAN e credenziali lette (sotto).
    if (_webDavAuthBlocked && !manual) return false;
    final generation = _sessionGeneration;
    // Wrap totale: lettura credenziali e costruzione client sono
    // fuori dal try del PROPFIND e possono lanciare (storage sicuro
    // irraggiungibile, config corrotta). Un watchdog non deve mai
    // produrre un'eccezione non gestita: esito = offline/false.
    try {
      final credentials = await _secureStorage.getWebDavCredentials();
      if (credentials == null ||
          _inTransition ||
          !_isCurrentSession(generation)) {
        return false;
      }
      // URL salvato invalido (legacy/corrotto) prima del gate: nessun
      // prompt per una destinazione che non partirà mai, motivo
      // invalidUrl invece di offline generico. Prima anche del
      // confronto identità, che canonicalizzando l'URL lancerebbe.
      final urlProblem = _savedUrlProblem(credentials.url);
      if (urlProblem != null) {
        if (_isCurrentSession(generation) && !_inTransition) {
          _reportInvalidSavedUrl(urlProblem);
        }
        return false;
      }
      if (_activeWebDavIdentity != _webDavIdentity(credentials)) {
        return false;
      }
      // Gate LAN: interattivo solo se check manuale/esplicito, mai
      // dal watchdog. Negato = nessuna rete, blocco auth intatto.
      final gate = await _localNetworkGate(
        interactive: manual,
        url: credentials.url,
      );
      if (!_gateAllowed(gate)) {
        if (_isCurrentSession(generation) && !_inTransition && mounted) {
          _reportGateBlocked(gate);
        }
        return false;
      }
      if (_inTransition || !_isCurrentSession(generation)) return false;
      // Client costruito PRIMA di azzerare l'auth-blocked: un throw
      // di costruzione (config corrotta) non deve sbloccare i
      // trigger automatici senza un tentativo effettivo.
      final client = _makeWebDavClient(credentials);
      try {
        // Riverifica a ridosso del PROPFIND: uno switch nella
        // finestra gate/costruzione non deve azzerare il blocco
        // della nuova identità.
        if (_inTransition ||
            !_isCurrentSession(generation) ||
            _activeWebDavIdentity != _webDavIdentity(credentials)) {
          return false;
        }
        if (manual) _webDavAuthBlocked = false;
        await client.propfind(const [], depth: 0);
        if (!mounted || !_isCurrentSession(generation)) return true;
        _networkSuccessCount++;
        state = state.copyWith(isOnline: true);
        _rememberOnline(true);
        return true;
      } on WebDavException catch (e) {
        if (!mounted || !_isCurrentSession(generation)) return false;
        if (e.kind == WebDavErrorKind.authentication ||
            e.kind == WebDavErrorKind.forbidden) {
          _webDavAuthBlocked = true;
          _stopConnectivityWatchdog();
          state = state.copyWith(
            isOnline: true,
            webdavErrorKind: () => e.kind,
            webdavConnectError: () => null,
            lastError: () => null,
            lastSyncMessage: () => null,
            lastSyncMessageKind: () => SyncMessageKind.error,
            lastSyncMessageReason: () => SyncMessageReason.auth,
          );
          return false;
        }
        final responded =
            e.kind != WebDavErrorKind.network &&
            e.kind != WebDavErrorKind.timeout &&
            e.kind != WebDavErrorKind.tls;
        state = state.copyWith(isOnline: responded);
        _rememberOnline(responded);
        return responded;
      } finally {
        client.close();
      }
    } on WebDavConnectException catch (e) {
      // Costruzione client o guardia per-richiesta del PROPFIND:
      // restrizione riattivata tra gate e costruzione (o durante
      // il prompt) è l'errore tipizzato dello switch, non un
      // offline generico. Come il gate negato, sessione intatta.
      if (_isCurrentSession(generation) && !_inTransition && mounted) {
        if (e.error == WebDavConnectError.httpBlockedBySetting) {
          _reportGateBlocked(LocalNetworkPermissionResult.httpBlockedBySetting);
        } else {
          state = state.copyWith(isOnline: false);
          _rememberOnline(false);
        }
      }
      return false;
    } catch (_) {
      // Solo se è ancora la stessa sessione: un fallimento vecchio
      // non deve riportare offline la sessione nuova.
      if (_isCurrentSession(generation)) {
        state = state.copyWith(isOnline: false);
        _rememberOnline(false);
      }
      return false;
    }
  }

  /// Controllo di raggiungibilità: [manual] vero solo su azione
  /// esplicita (gate LAN interattivo); watchdog/resume/startup
  /// passano false e non mostrano mai il prompt.
  Future<bool> checkConnection({required bool manual}) async {
    if (_inTransition) return false;
    if (state.isWebDav) return _checkWebDavConnection(manual: manual);
    final generation = _sessionGeneration;
    final serverUrl = state.serverUrl;
    final mark = _reachabilityMark();
    // URL salvato invalido (legacy/corrotto) prima del gate: nessun
    // prompt, motivo invalidUrl invece di offline generico.
    final urlProblem = serverUrl.trim().isEmpty
        ? null
        : _savedUrlProblem(serverUrl);
    if (urlProblem != null) {
      if (_isCurrentSession(generation) && !_inTransition) {
        _reportInvalidSavedUrl(urlProblem);
      }
      return false;
    }
    bool stale() =>
        !mounted ||
        _inTransition ||
        !_isCurrentSession(generation) ||
        state.isWebDav ||
        serverUrl != state.serverUrl;
    // Gate LAN una volta prima dei tentativi health: negato =
    // nessuna richiesta (nemmeno i retry), messaggio dedicato.
    final gate = await _localNetworkGate(interactive: manual, url: serverUrl);
    if (!_gateAllowed(gate)) {
      if (_isCurrentSession(generation) && !_inTransition) {
        _reportGateBlocked(gate);
      }
      return false;
    }
    // Switch/dispose durante il gate: niente health sul vecchio
    // server, niente esito scritto sulla nuova sessione.
    if (stale()) return false;
    bool isOnline = false;

    for (int attempt = 1; attempt <= _maxRetryAttempts; attempt++) {
      if (stale()) return false;
      isOnline = await _apiService.checkHealth(serverUrl);
      if (isOnline) break;
      // Niente retry verso il vecchio server dopo switch/dispose.
      if (stale()) return false;
      if (attempt < _maxRetryAttempts) {
        await Future.delayed(_retryDelay);
      }
    }

    if (!mounted) return isOnline;
    if (stale()) return false;
    if (isOnline) {
      _networkSuccessCount++;
    } else if (_reachedServerSince(mark)) {
      // Mentre questo controllo falliva, un'altra richiesta (sync o
      // impostazioni) è riuscita: il server era raggiungibile e l'indicatore
      // non va riportato a Offline da un esito ormai vecchio. Il valore di
      // ritorno resta quello del controllo.
      return isOnline;
    }
    state = state.copyWith(isOnline: isOnline);
    _rememberOnline(isOnline);
    return isOnline;
  }

  static String _normalizedServerUrl(String url) =>
      url.trim().replaceAll(RegExp(r'/+$'), '');

  static String _accountIdentity(String serverUrl, String userId) =>
      '${_normalizedServerUrl(serverUrl)}|$userId';

  /// Cambio account: i dati locali dell'utenza precedente non devono essere
  /// mostrati né spinti sul server della nuova. Si cancellano note, cartelle
  /// e stato di sync (cursore compreso) e si azzerano i notifier; restano
  /// invece le preferenze di aspetto, che non appartengono a un account.
  Future<void> _resetForAccountSwitch(String newIdentity) async {
    _resyncRequested = false;
    _inactivityTimer?.cancel();
    _noteSwitchDebounceTimer?.cancel();
    _folderStructureDebounceTimer?.cancel();
    _noteMutationDebounceTimer?.cancel();
    _capsByUrl.clear();
    _attachmentsDebounceTimer?.cancel();
    // I trasferimenti in corso appartengono all'account precedente.
    _ref.read(attachmentTransferServiceProvider).invalidate();

    // Attende anche le scritture di cartelle già accodate: una cascade o un
    // upsert partito prima del reset non deve scrivere dopo la cancellazione.
    await _ref.read(folderProvider.notifier).flushPendingWrites();
    // Annulla/attende l'autosave prima della cancellazione: un upsert tardivo
    // riscriverebbe una nota appena eliminata.
    await _ref.read(notesProvider.notifier).prepareForAccountReset();
    // I criteri di ordinamento e gli ordini manuali ora appartengono
    // all'account: non devono passare al successivo.
    await _ref.read(notesProvider.notifier).clearOrdering();
    await _notesDao.hardDeleteAll();
    await _foldersDao.hardDeleteAll();
    // Allegati: righe E file locali (privacy). Solo nel cambio account, non
    // nel semplice logout (contratto §7.6). Le righe NON sono best-effort:
    // se restassero, sarebbero mostrate e pushate sul nuovo account. I file
    // sono best-effort (wipeAll inghiotte i propri errori): senza righe non
    // vengono né mostrati né sincronizzati.
    await _attachmentsDao.hardDeleteAll();
    await _ref.read(attachmentStoreProvider).wipeAll();
    await PdfPositionStore.clear();
    await _syncMetaDao.clearSyncState(accountIdentity: newIdentity);
    // La posizione salvata (nota/cartella aperta) appartiene all'account
    // precedente e non deve essere ripresa dal nuovo.
    await SessionStateService.clear();

    _orderingVersion = 0;
    _orderingSnapshot = _emptyOrderingJson;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefLastSyncTime);
    await prefs.remove(_prefOrderingVersion);
    await prefs.remove(_prefOrderingSnapshot);
    await prefs.remove(_prefQuotaExceeded);

    await _ref.read(folderProvider.notifier).refreshFromDb();
    await _ref.read(notesProvider.notifier).refreshFromDb();
    _attachmentBridge?.notifyChanged();

    if (mounted) {
      state = state.copyWith(
        lastSyncTime: () => null,
        lastSyncMessage: () => null,
        lastSyncMessageKind: () => null,
        lastError: () => null,
        quotaExceeded: false,
        storageUsageBytes: 0,
        storageQuotaBytes: 0,
        quotaUsageKnown: false,
        quotaTotalKnown: false,
        storageAvailableBytes: () => null,
        lastSyncMessageReason: () => null,
      );
    }
  }

  /// Gate UNICO del permesso di rete locale per ogni percorso di
  /// rete (sync, pump allegati, check, settings, reset, preview,
  /// login/connect, revoche logout): nessun percorso chiama
  /// `ensureForUrl` per conto suo.
  ///
  /// Senza [url] vale l'URL ATTIVO secondo il trasporto (backend:
  /// [SyncConfig.serverUrl]; WebDAV: URL DAV delle credenziali
  /// salvate). Con [url] esplicito vale quella destinazione
  /// (login/preview/connect non ancora attivi, revoca sulla sessione
  /// salvata). URL vuoto = nessuna destinazione: passa, perché il
  /// chiamante gestisce già sessione/credenziali assenti senza rete.
  ///
  /// [interactive] vero SOLO su azione esplicita dell'utente
  /// (login, collegamento, preview, sync/download/retry manuale,
  /// check manuale, reset ordering): è l'unico caso in cui il
  /// prompt Android può comparire. Automatici (pump, watchdog,
  /// settings, logout) controllano senza prompt. URL pubblici e
  /// VPN/CGNAT/.ts.net non sono gated dal permesso (vedi
  /// `isLocalNetworkServerUrl`); http fuori allowlist con
  /// restrizione attiva è invece rifiutato sempre, prima di DNS e
  /// rete, e con restrizione spenta procede senza controllo di
  /// privatezza (prompt solo se un nome risolve anche in LAN
  /// fisica e il permesso è negato).
  ///
  /// Ritorna l'esito tipizzato: su [denied] o
  /// [httpBlockedBySetting] il chiamante NON deve partire con
  /// nessuna richiesta di rete e riporta il motivo specifico (mai
  /// un generico irraggiungibile).
  Future<LocalNetworkPermissionResult> _localNetworkGate({
    required bool interactive,
    String? url,
  }) async {
    final target =
        url ??
        (state.isWebDav
            ? (await _secureStorage.getWebDavCredentials())?.url ?? ''
            : state.serverUrl);
    if (target.isEmpty) return LocalNetworkPermissionResult.notNeeded;
    try {
      return await _localNetworkPermission.ensureForUrl(
        target,
        interactive: interactive,
        restrictHttpToLocalNetwork: state.restrictHttpToLocalNetwork,
      );
    } catch (_) {
      // Canale permesso in errore imprevisto: come nel servizio,
      // non blocca il tentativo (l'OS applica comunque la Local
      // Network Protection) e non deve mai rompere un logout. La
      // restrizione http non passa di qui: il suo controllo è
      // interno al servizio, prima del canale, e i client la
      // riverificano a ogni richiesta.
      return LocalNetworkPermissionResult.notNeeded;
    }
  }

  static bool _gateAllowed(LocalNetworkPermissionResult result) =>
      result == LocalNetworkPermissionResult.notNeeded ||
      result == LocalNetworkPermissionResult.granted;

  static WebDavConnectError _webDavGateError(
    LocalNetworkPermissionResult result,
  ) => switch (result) {
    LocalNetworkPermissionResult.httpBlockedBySetting =>
      WebDavConnectError.httpBlockedBySetting,
    _ => WebDavConnectError.localNetworkPermissionDenied,
  };

  bool _httpBlockedBySetting(String url) =>
      state.restrictHttpToLocalNetwork && isHttpOutsideLocalAllowlist(url);

  /// Ri-gate restrizione su una destinazione già risolta: se è stata
  /// riattivata dopo l'ultimo gate (probe, anteprima, dialog di
  /// conferma), l'errore tipizzato dello switch ferma il chiamante
  /// prima di qualsiasi effetto distruttivo o salvataggio.
  void _throwIfHttpBlockedBySetting(String url) {
    if (_httpBlockedBySetting(url)) {
      throw const WebDavConnectException(
        WebDavConnectError.httpBlockedBySetting,
      );
    }
  }

  /// Come [_throwIfHttpBlockedBySetting], ma con l'errore tipizzato
  /// del login backend ([HttpBlockedBySettingException], quello che
  /// `_loginErrorReason`/`_loginErrorMessage` traducono in motivo
  /// httpBlockedBySetting).
  void _throwIfHttpBlockedBySettingForLogin(String url) {
    if (_httpBlockedBySetting(url)) {
      throw const HttpBlockedBySettingException(
        LocalNetworkPermissionResult.httpBlockedBySetting,
      );
    }
  }

  /// Messaggio card per gate bloccato: motivo tipizzato dedicato
  /// (permesso LAN negato o restrizione http attiva), mai
  /// mascherato da "irraggiungibile". Sessione e dati
  /// locali restano intatti in tutti i casi. Non tocca `isSyncing`:
  /// chi possiede il giro lo chiude.
  void _reportGateBlocked(LocalNetworkPermissionResult result) {
    if (!mounted) return;
    final (message, reason) = switch (result) {
      LocalNetworkPermissionResult.httpBlockedBySetting => (
        _apiService.httpBlockedBySettingMessage,
        SyncMessageReason.httpBlockedBySetting,
      ),
      _ => (
        _apiService.localNetworkPermissionMessage,
        SyncMessageReason.localNetworkPermission,
      ),
    };
    state = state.copyWith(
      isOnline: false,
      webdavErrorKind: () => null,
      webdavConnectError: () => null,
      lastError: () => message,
      lastSyncMessage: () => null,
      lastSyncMessageKind: () => SyncMessageKind.error,
      lastSyncMessageReason: () => reason,
    );
    _rememberOnline(false);
  }

  /// Problema di validazione di un URL già salvato (legacy/corrotto:
  /// login/connect validano prima di salvare), o null se è valido.
  /// Va controllato PRIMA del gate LAN: un URL invalido ma
  /// classificato LAN non deve far comparire il prompt per una
  /// destinazione che non partirà mai.
  ServerUrlProblem? _savedUrlProblem(String url) {
    try {
      // Forma soltanto: un http fuori allowlist salvato non è "URL
      // invalido", è il gate a rifiutarlo col motivo giusto
      // (restrizione attiva) conservando la sessione.
      cleanServerUrl(url, allowHttpOutsideLocalAllowlist: true);
      return null;
    } on ServerUrlException catch (e) {
      return e.problem;
    }
  }

  /// Messaggio card per URL salvato invalido: motivo tipizzato
  /// dedicato, mai offline generico. Non tocca `isSyncing`: chi
  /// possiede il giro lo chiude.
  void _reportInvalidSavedUrl(ServerUrlProblem problem) {
    if (!mounted) return;
    state = state.copyWith(
      isOnline: false,
      webdavErrorKind: () =>
          state.isWebDav ? WebDavErrorKind.invalidConfig : null,
      webdavConnectError: () => null,
      lastError: () => _apiService.invalidServerUrlMessage(problem),
      lastSyncMessage: () => null,
      lastSyncMessageKind: () => SyncMessageKind.error,
      lastSyncMessageReason: () => SyncMessageReason.invalidUrl,
    );
    _rememberOnline(false);
  }

  String _loginErrorMessage(Object error) {
    if (error is LocalNetworkPermissionDeniedException) {
      return _apiService.localNetworkPermissionMessage;
    }
    if (error is HttpBlockedBySettingException) {
      return _apiService.httpBlockedBySettingMessage;
    }
    if (error is SyncApiException) return error.message;
    if (error is TimeoutException) {
      return 'Tempo scaduto durante la connessione al server';
    }
    if (error is FormatException) {
      return _apiService.invalidServerResponseShortMessage;
    }
    return _apiService.connectionErrorHintMessage;
  }

  /// Conteggi della libreria locale per la conferma pre-wipe (DATA-01).
  /// Prima si flushano autosave e scritture cartelle accodate: anche il
  /// testo ancora in debounce è un dato locale che il wipe cancellerebbe e
  /// deve rientrare nei conteggi (specie tra i non sincronizzati).
  Future<AccountSwitchWipeInfo> _localDataCounts() async {
    await _ref.read(notesProvider.notifier).flushPendingSaves();
    await _ref.read(folderProvider.notifier).flushPendingWrites();
    final dirtyAttachmentIds = <String>{
      for (final row in await _attachmentsDao.getDirtyForPush()) row.id,
      for (final row in await _attachmentsDao.getPendingUploads()) row.id,
    };
    return AccountSwitchWipeInfo(
      notes: await _notesDao.countActive(),
      folders: await _foldersDao.countActive(),
      attachments: (await _attachmentsDao.getAllActive()).length,
      unsynced:
          (await _notesDao.dirtyIds()).length +
          (await _foldersDao.dirtyIds()).length +
          dirtyAttachmentIds.length,
    );
  }

  /// Login interattivo. Ritorna `true` se l'autenticazione è riuscita e la
  /// sessione è stata salvata; l'esito della sync iniziale è nello stato
  /// (`lastSyncMessageKind`), non in questo valore (UX-05).
  ///
  /// DATA-01/UX-01: se il login cambierebbe identità e cancellerebbe dati
  /// locali, [confirmAccountSwitch] viene interpellato DOPO l'autenticazione
  /// (solo allora si conosce la nuova identità) ma PRIMA di qualsiasi
  /// cancellazione, con i conteggi. Senza callback, o con risposta negativa,
  /// il login è annullato: dati e sessione precedente restano intatti
  /// (annullare non è un logout). SEC-03: `state.serverUrl`/`isAuthenticated`
  /// non vengono sovrascritti prima del successo.
  Future<bool> login({
    required String serverUrl,
    required String username,
    required String password,
    AccountSwitchConfirmation? confirmAccountSwitch,
  }) async {
    // Se il login parte mentre `_init` sta ancora leggendo le credenziali
    // salvate, senza questa attesa `_init` potrebbe applicare per ultimo lo
    // stato del vecchio account (o `isAuthenticated: false`) sopra quello
    // appena impostato dal login.
    await initialized;
    if (!mounted) return false;
    final generation = ++_sessionGeneration;
    final transition = _beginTransition();
    final normalizedUrl = _normalizedServerUrl(serverUrl);
    final wasAuthenticated = state.isAuthenticated;
    final wasOnline = state.isOnline;
    // Solo il flag di attività: serverUrl/isAuthenticated/username restano
    // quelli della sessione precedente finché il login non riesce (SEC-03),
    // così un fallimento o un annullamento non li lascia incoerenti con le
    // credenziali salvate.
    state = state.copyWith(
      isSyncing: true,
      lastError: () => null,
      lastSyncMessageReason: () => null,
    );

    // Vero da quando il login ha iniziato a distruggere/sostituire lo stato
    // precedente (wipe o salvataggio della nuova sessione): da lì in poi un
    // fallimento deve chiudere la sessione, perché quella vecchia non è più
    // coerente coi dati locali. Prima, un fallimento la preserva.
    var destructiveStarted = false;
    var abortedByUser = false;

    try {
      // URL invalido/non consentito prima del gate: nessun prompt
      // per una destinazione che non partirà mai, messaggio URL
      // tipizzato invece di un errore server.
      try {
        cleanServerUrl(normalizedUrl, allowHttpOutsideLocalAllowlist: true);
      } on ServerUrlException catch (e) {
        throw SyncApiException(
          _apiService.invalidServerUrlMessage(e.problem),
          400,
          const [],
          SyncApiException.invalidServerUrlCode,
        );
      }
      // Server in LAN su Android 17: senza il permesso di rete locale
      // la connessione resterebbe in timeout silenzioso. Il login è
      // un'azione esplicita: è il momento giusto per il prompt.
      final gate = await _localNetworkGate(
        interactive: true,
        url: normalizedUrl,
      );
      if (!_gateAllowed(gate)) {
        throw gate == LocalNetworkPermissionResult.denied
            ? const LocalNetworkPermissionDeniedException()
            : HttpBlockedBySettingException(gate);
      }
      if (!_isCurrentSession(generation)) return false;
      // Login interattivo: budget complessivo di 10 s. Gli errori transitori
      // (timeout, rete, 429/500/503/504) vengono ritentati finché c'è tempo;
      // credenziali errate e altri errori definitivi si fermano subito.
      final response = await _loginWithRetry(
        serverUrl: normalizedUrl,
        username: username,
        password: password,
      );
      // Un secondo login (o un logout) è partito mentre questa richiesta era
      // in volo: non sovrascrivere credenziali e stato della sessione nuova.
      if (!_isCurrentSession(generation)) return false;

      final applied = await _withSessionWriteLock(() async {
        if (!_isCurrentSession(generation)) return false;

        final newIdentity = _accountIdentity(normalizedUrl, response.userId);
        final previousIdentity = await _syncMetaDao.getAccountIdentity();
        String? previousUserId;
        try {
          previousUserId = await _secureStorage.getUserId();
        } catch (_) {}
        final previousUrl = await _secureStorage.getServerUrl();

        // `previousIdentity` è la fonte nuova; il confronto con userId/URL
        // salvati copre chi arriva da una versione precedente (dove
        // l'identità in `sync_meta` non esisteva ancora).
        final switchedByIdentity =
            previousIdentity != null && previousIdentity != newIdentity;
        // Installazione legacy senza identity e senza userId: le righe locali
        // non sono attribuibili con certezza a nessun account. Un cursore
        // avanzato è prova di una sync precedente, ma anche un cursore 0 con
        // note/cartelle presenti può essere la libreria di un account uscito
        // da una versione pre-identità. Solo un database creato da questa
        // versione (marcatore locale) può adottare in sicurezza le note
        // scritte offline prima del primo login; in tutti gli altri casi si
        // azzera, perché un push cross-account è peggio della perdita di dati
        // locali non attribuibili.
        final hasLocalData =
            await _notesDao.hasAny() ||
            await _foldersDao.hasAny() ||
            (await _attachmentsDao.getAllActive()).isNotEmpty;
        final legacyWithoutOwner =
            previousIdentity == null &&
            (previousUserId == null || previousUserId.isEmpty) &&
            !await _syncMetaDao.hasFreshLibraryMarker() &&
            (await _syncMetaDao.getSyncCursor() > 0 || hasLocalData);
        final switchedByLegacy =
            previousIdentity == null &&
            ((previousUserId != null &&
                    previousUserId.isNotEmpty &&
                    (previousUserId != response.userId ||
                        _normalizedServerUrl(previousUrl ?? '') !=
                            normalizedUrl)) ||
                legacyWithoutOwner);
        if (switchedByIdentity || switchedByLegacy) {
          // DATA-01: prima del wipe, se c'è qualcosa da perdere, conferma
          // esplicita con conteggi. Fail-closed: senza callback si annulla.
          final counts = await _localDataCounts();
          if (!_isCurrentSession(generation)) return false;
          // Anche una libreria di sole cancellazioni dirty non
          // sincronizzate merita conferma: azzerarla senza dirlo farebbe
          // «risorgere» le note dagli altri dispositivi (review-02 P2-8).
          if (counts.total > 0 || counts.unsynced > 0) {
            final confirmed =
                confirmAccountSwitch != null &&
                await confirmAccountSwitch(counts);
            if (!_isCurrentSession(generation)) return false;
            if (!confirmed) {
              abortedByUser = true;
              return false;
            }
          }
          // Ri-gate ripetuto subito dopo la conferma (e i conteggi):
          // il dialog resta aperto a piacere, e riattivare la
          // restrizione in quella finestra non deve far partire
          // wipe o salvataggio verso http fuori allowlist. Ancora
          // prima di destructiveStarted, quindi sessione precedente
          // e dati intatti, watchdog riavviato dal catch. La
          // richiesta auth è già partita (e riuscita) prima del
          // flip: non è annullabile, il token ricevuto viene
          // scartato senza salvarlo né usarlo.
          _throwIfHttpBlockedBySettingForLogin(normalizedUrl);
          destructiveStarted = true;
          await _resetForAccountSwitch(newIdentity);
        } else {
          await _syncMetaDao.setAccountIdentity(newIdentity);
        }
        if (!_isCurrentSession(generation)) return false;

        // Una sola scrittura atomica: token, refresh, URL e identità sono
        // sempre abbinati. Se il processo muore qui, o la sessione vecchia o
        // quella nuova è integra, mai un misto delle due.
        destructiveStarted = true;
        await _secureStorage.saveSession(
          StoredSession(
            token: response.token,
            refreshToken: response.refreshToken,
            serverUrl: normalizedUrl,
            username: response.username,
            userId: response.userId,
          ),
        );
        // Valori non segreti usati solo dal riconoscimento account legacy:
        // un loro errore non deve far fallire un login già persistito.
        try {
          await _secureStorage.saveServerUrl(normalizedUrl);
          await _secureStorage.saveUserId(response.userId);
        } catch (_) {}
        await _saveTokenExpiry(response.expiresAt);
        if (!_isCurrentSession(generation)) return false;

        _clearFullResyncGate(resetDeletionWindow: true);
        // Switch di trasporto: pump vecchia invalidata e bundle
        // WebDAV inattivo rimosso (un solo bundle attivo alla volta).
        _ref.read(attachmentTransferServiceProvider).invalidate();
        // Bundle inattivo rimosso se presente e rimovibile; se lo
        // storage sicuro è irraggiungibile il login non deve fallire:
        // trasporto persistito + guardia identità a startup impediscono
        // comunque l'uso del bundle residuo.
        try {
          if (await _secureStorage.getWebDavCredentials() != null) {
            await _secureStorage.clearWebDavCredentials();
          }
        } catch (_) {}
        _webDavAuthBlocked = false;
        _activeWebDavIdentity = null;
        await _persistTransport(SyncTransport.backend);
        // Switch diretto senza logout: un payload settings deferred
        // o accodato sotto la vecchia identità non deve partire
        // sulla nuova al primo flush. Discard a ridosso del cambio
        // stato (nessun await in mezzo): una modifica successiva è
        // già della nuova identità e non viene persa. Re-login della
        // stessa identità: payload conservato.
        if (wasAuthenticated &&
            (state.isWebDav || switchedByIdentity || switchedByLegacy)) {
          _ref.read(settingsProvider.notifier).discardPendingPush();
        }
        state = state.copyWith(
          transport: SyncTransport.backend,
          serverUrl: normalizedUrl,
          isAuthenticated: true,
          isOnline: true,
          username: () => response.username,
          webdavFolder: () => null,
          webdavHost: () => null,
          webdavIsUnencryptedHttp: false,
          webdavErrorKind: () => null,
          webdavConnectError: () => null,
          quotaKnown: true,
          quotaExceeded: false,
          quotaUsageKnown: true,
          quotaTotalKnown: true,
          storageAvailableBytes: () => null,
          isSyncing: false,
          lastError: () => null,
          lastSyncMessageReason: () => null,
        );
        // Quota azzerata anche su disco: un true persistito dalla
        // sessione precedente non deve riemergere al riavvio.
        unawaited(_persistQuotaExceeded(false));
        _rememberOnline(true);
        return true;
      });
      if (!applied) {
        if (abortedByUser && _isCurrentSession(generation)) {
          // Annullamento ≠ logout: sessione precedente e dati intatti.
          _resyncRequested = false;
          state = state.copyWith(
            isSyncing: false,
            lastError: () => null,
            lastSyncMessage: () => null,
            lastSyncMessageKind: () => SyncMessageKind.warning,
            lastSyncMessageReason: () => SyncMessageReason.cancelled,
          );
          if (wasAuthenticated) _startConnectivityWatchdog();
        }
        return false;
      }

      _endTransition(transition, drain: false);
      _startConnectivityWatchdog();

      // Fetch remote settings & run initial sync. L'esito della sync resta
      // visibile in lastSyncMessageKind: la UI non deve annunciare
      // «sincronizzazione completata» se questo giro è fallito (UX-05).
      await fetchRemoteUserSettings();
      // Primo giro = drain della transizione: se si accoda dietro un
      // giro stale che poi fallisce, va servito comunque.
      await triggerSync(fromTransitionDrain: true);

      return _isCurrentSession(generation);
    } catch (e) {
      if (_isCurrentSession(generation)) {
        _resyncRequested = false;
        if (destructiveStarted) {
          // Wipe/salvataggio già iniziati: la vecchia sessione non è più
          // coerente coi dati locali e non deve restare riutilizzabile (né
          // inviabile al nuovo server): si cancella l'intera sessione.
          // Il discard settings del percorso riuscito qui non è ancora
          // avvenuto: senza, un payload nato sotto la vecchia identità
          // sopravviverebbe alla chiusura e partirebbe sul prossimo
          // login (wasAuthenticated ormai false, nessun discard lì).
          // Sincrono, prima di ogni await che potrebbe a sua volta
          // fallire.
          _ref.read(settingsProvider.notifier).discardPendingPush();
          await _withSessionWriteLock(() async {
            if (_sessionGeneration != generation) return;
            await _clearAuthCredentials();
          });
          final nextOnline = _serverRespondedTo(e);
          state = state.copyWith(
            serverUrl: normalizedUrl,
            isAuthenticated: false,
            isOnline: nextOnline,
            isSyncing: false,
            username: () => null,
            lastError: () => _loginErrorMessage(e),
            lastSyncMessageKind: () => SyncMessageKind.error,
            lastSyncMessageReason: () => _loginErrorReason(e),
          );
          _rememberOnline(nextOnline);
        } else {
          // Fallimento prima di toccare alcunché (credenziali errate, rete,
          // conferma non ottenuta): la sessione precedente resta valida.
          final nextOnline = wasAuthenticated
              ? wasOnline
              : _serverRespondedTo(e);
          state = state.copyWith(
            isSyncing: false,
            isOnline: nextOnline,
            lastError: () => _loginErrorMessage(e),
            lastSyncMessageKind: () => SyncMessageKind.error,
            lastSyncMessageReason: () => _loginErrorReason(e),
          );
          if (!wasAuthenticated) _rememberOnline(nextOnline);
          if (wasAuthenticated) _startConnectivityWatchdog();
        }
      }
      return false;
    } finally {
      _endTransition(transition);
    }
  }

  SyncMessageReason _loginErrorReason(Object e) {
    // Gate LAN e URL invalido sono errori locali tipizzati: mai
    // mascherati da irraggiungibile/errore server (il 400 locale di
    // _cleanUrl porta un code distinto dal 400 del server).
    if (e is LocalNetworkPermissionDeniedException) {
      return SyncMessageReason.localNetworkPermission;
    }
    if (e is HttpBlockedBySettingException) {
      return SyncMessageReason.httpBlockedBySetting;
    }
    if (_isAccountBlocked(e)) return SyncMessageReason.accountBlocked;
    if (e is SyncApiException) {
      if (e.code == SyncApiException.httpBlockedBySettingCode) {
        return SyncMessageReason.httpBlockedBySetting;
      }
      if (e.code == SyncApiException.invalidServerUrlCode) {
        return SyncMessageReason.invalidUrl;
      }
      return switch (e.statusCode) {
        401 || 403 => SyncMessageReason.auth,
        429 => SyncMessageReason.rateLimited,
        502 => SyncMessageReason.invalidResponse,
        503 => SyncMessageReason.serverBusy,
        _ when e.statusCode != null => SyncMessageReason.serverError,
        _ => SyncMessageReason.unreachable,
      };
    }
    if (e is TimeoutException) return SyncMessageReason.unreachable;
    if (e is FormatException) return SyncMessageReason.invalidResponse;
    return SyncMessageReason.unreachable;
  }

  Future<void> logout() async {
    // Contratto pubblico: sul trasporto WebDAV il logout È la
    // disconnessione WebDAV (niente revoca backend, bundle rimosso).
    // `initialized` è sicuro: _init non lancia mai.
    await initialized;
    if (state.isWebDav) {
      await disconnectWebDav();
      return;
    }
    final generation = ++_sessionGeneration;
    final transition = _beginTransition();
    // Tutto il corpo nel try/finally: se anche solo la lettura della
    // sessione lancia (keystore illeggibile), la transizione non deve
    // trapelare — resterebbe attiva per sempre e ogni trigger si
    // accoderebbe senza mai partire (sync morta fino al riavvio).
    try {
      _ref.read(settingsProvider.notifier).discardPendingPush();
      _inactivityTimer?.cancel();
      _noteSwitchDebounceTimer?.cancel();
      _folderStructureDebounceTimer?.cancel();
      _noteMutationDebounceTimer?.cancel();
      _stopConnectivityWatchdog();

      // Revoca il token anche lato server (best effort): senza questo
      // il JWT resterebbe valido fino a scadenza anche dopo il logout.
      // Il refresh token permette al server di chiudere la famiglia
      // anche se l'access token è già scaduto. Se la sessione non è
      // leggibile si salta la revoca, ma la chiusura locale avviene
      // comunque: l'utente ha chiesto di uscire.
      StoredSession? session;
      try {
        session = await _secureStorage.getSession();
      } catch (_) {
        session = null;
      }
      final token = session?.token;
      final refreshToken = session?.refreshToken;
      // SEC-03: access+refresh token vanno solo al server della
      // sessione, mai a un URL divergente presente nello stato in RAM.
      final url = session?.serverUrl ?? '';
      // Gate LAN non interattivo: mai un prompt durante il logout.
      // Negato = revoca saltata, chiusura locale comunque.
      if (token != null &&
          token.isNotEmpty &&
          url.isNotEmpty &&
          _gateAllowed(await _localNetworkGate(interactive: false, url: url))) {
        await _apiService.logout(
          baseUrl: url,
          token: token,
          refreshToken: refreshToken,
        );
      }

      await _finishLogout(generation);
    } finally {
      _endTransition(transition, drain: false);
    }
  }

  /// Chiude tutte le sessioni dell'utente, su ogni dispositivo. Prova prima
  /// la revoca lato server (con refresh automatico se l'access token è
  /// scaduto), poi chiude comunque la sessione locale.
  Future<bool> logoutAllDevices() async {
    await initialized;
    if (state.isWebDav) {
      // Nessuna revoca "tutti i dispositivi" su WebDAV: si disconnette
      // localmente e si dichiara false (revoca globale non avvenuta).
      await disconnectWebDav();
      return false;
    }
    final generation = _sessionGeneration;
    final transition = _beginTransition();
    var revoked = false;
    // Come logout(): corpo intero nel try/finally, la transizione non
    // trapela nemmeno se la lettura della sessione lancia.
    try {
      _ref.read(settingsProvider.notifier).discardPendingPush();
      _inactivityTimer?.cancel();
      _noteSwitchDebounceTimer?.cancel();
      _folderStructureDebounceTimer?.cancel();
      _noteMutationDebounceTimer?.cancel();
      _stopConnectivityWatchdog();

      // SEC-03: destinazione dal record di sessione, non dallo stato
      // in RAM. Sessione illeggibile = revoca saltata, chiusura
      // locale comunque.
      String url;
      try {
        url = (await _secureStorage.getSession())?.serverUrl ?? '';
      } catch (_) {
        url = '';
      }
      // Gate LAN non interattivo come logout(): negato = revoca
      // globale saltata (revoked resta false), chiusura locale
      // comunque, nessun prompt.
      if (url.isNotEmpty &&
          _gateAllowed(await _localNetworkGate(interactive: false, url: url))) {
        try {
          revoked = await _authorizedRequest(
            expectedServerUrl: url,
            (token) => _apiService.logoutAll(baseUrl: url, token: token),
          );
        } catch (_) {
          // La sessione locale viene chiusa comunque: l'utente ha
          // chiesto di uscire. Il chiamante usa `revoked` per
          // distinguere l'avviso.
        }
      }

      // Un login partito durante la revoca ha la precedenza: non
      // cancellare le sue credenziali.
      if (!_isCurrentSession(generation)) {
        _endTransition(transition);
        return revoked;
      }
      final endedGeneration = ++_sessionGeneration;
      await _finishLogout(endedGeneration);
      _endTransition(transition, drain: false);
      return revoked;
    } finally {
      // Rete di sicurezza per ogni uscita anticipata/eccezione: no-op
      // se la transizione è già stata chiusa sopra.
      _endTransition(transition, drain: false);
    }
  }

  Future<void> _finishLogout(int generation) async {
    _clearFullResyncGate(resetDeletionWindow: true);
    // Se nel frattempo è partito un nuovo login, non cancellare le sue
    // credenziali appena scritte: la sessione nuova vince.
    await _withSessionWriteLock(() async {
      if (_sessionGeneration != generation) return;
      await _stampCurrentAccountIdentity();
      await _clearAuthCredentials();
    });
    if (!_isCurrentSession(generation)) return;
    // Logout esplicito: i dati locali restano (offline-first), ma la
    // posizione dell'interfaccia non deve riaprire note dell'account uscito.
    await SessionStateService.clear();
    _ref.read(attachmentTransferServiceProvider).invalidate();
    _activeWebDavIdentity = null;
    state = state.copyWith(
      isAuthenticated: false,
      isSyncing: false,
      username: () => null,
      webdavFolder: () => null,
      webdavHost: () => null,
      webdavIsUnencryptedHttp: false,
      webdavErrorKind: () => null,
      webdavConnectError: () => null,
      lastSyncMessage: () => null,
      lastSyncMessageKind: () => null,
      lastSyncMessageReason: () => null,
      lastError: () => null,
      quotaExceeded: false,
      quotaUsageKnown: false,
      quotaTotalKnown: false,
      storageAvailableBytes: () => null,
      storageUsageBytes: 0,
      storageQuotaBytes: 0,
    );
    await _persistQuotaExceeded(false);
  }

  // --- Collegamento WebDAV (API pubblica per la UI) -----------------------

  Future<bool> _webDavRequiresWipe(String newIdentity) async {
    final previousIdentity = await _syncMetaDao.getAccountIdentity();
    if (previousIdentity != null) return previousIdentity != newIdentity;
    // Nessuna identità registrata: adozione sicura solo per libreria
    // fresca o vuota (stessa regola del login backend).
    final hasLocalData =
        await _notesDao.hasAny() ||
        await _foldersDao.hasAny() ||
        (await _attachmentsDao.getAllActive()).isNotEmpty;
    if (!hasLocalData) return false;
    if (await _syncMetaDao.hasFreshLibraryMarker() &&
        await _syncMetaDao.getSyncCursor() == 0) {
      return false;
    }
    return true;
  }

  Future<WebDavConnectPreview> _buildWebDavPreview(
    WebDavResolvedTarget target,
    StoredWebDavCredentials credentials,
  ) async {
    final identity = _webDavIdentity(credentials);
    String? localVaultId;
    try {
      final webDavState = await WebDavStateStore.forCredentials(
        credentials,
        dao: _syncMetaDao,
      ).load();
      if (webDavState.hasPartialHistory) {
        // Stessa guardia del runner: storia parziale (vault/hash
        // mancanti) non si adotta in silenzio nemmeno in anteprima
        // (vaultMismatch resterebbe false e il primo giro
        // adotterebbe la libreria remota).
        throw const WebDavConnectException(
          WebDavConnectError.localStateInconsistent,
        );
      }
      localVaultId = webDavState.vaultId;
    } on FormatException {
      // Stato corrotto/futuro: errore tipizzato con recupero
      // esplicito, mai anteprima "come primo sync" silenziosa.
      throw const WebDavConnectException(
        WebDavConnectError.localStateUnreadable,
      );
    }
    // Stato dello storage, non inferenza UI: probe senza segreti
    // (chiave dedicata, valore costante) così anche il PRIMO
    // collegamento annuncia in anteprima se il bundle resterà solo
    // in memoria, prima della conferma — non solo con l'avviso
    // tipizzato post-connect.
    final memoryOnly = await _secureStorage.probeWebDavCredentialsMemoryOnly();
    return WebDavConnectPreview(
      host: Uri.parse(target.url).host,
      folder: target.folder,
      // Classificazione SEMPRE con opt-in ammesso: il flag descrive
      // l'indirizzo (http non cifrato fuori allowlist locale), non
      // la posizione corrente dello switch. Con la restrizione
      // attiva un nome http darebbe false e la card connessa dopo
      // un flip dello switch resterebbe senza avviso.
      isUnencryptedHttp: isUnencryptedHttpServerUrl(
        target.url,
        allowHttpOutsideLocalAllowlist: true,
      ),
      memoryOnlyCredentials: memoryOnly,
      localNoteCount: await _notesDao.countActive(),
      remoteNoteCount:
          target.manifest?.notes
              .where((n) => n.note.deletedAt == null)
              .length ??
          0,
      // Totali attivi con somme saturate: mostrati nel dialog e
      // usati dalla soglia di conferma, mai come tetto download.
      remoteNoteBytes: saturatingByteSum([
        for (final n in target.manifest?.notes ?? const [])
          if (n.note.deletedAt == null) n.size,
      ]),
      remoteAttachmentCount:
          target.manifest?.attachments
              .where((a) => a.deletedAt == null)
              .length ??
          0,
      remoteAttachmentBytes: saturatingByteSum([
        for (final a in target.manifest?.attachments ?? const [])
          if (a.deletedAt == null) a.sizeBytes,
      ]),
      remoteHasUnknownFiles: target.remoteHasUnknownFiles,
      remoteEmpty: target.remoteEmpty,
      vaultMismatch:
          localVaultId != null &&
          target.manifest != null &&
          localVaultId != target.manifest!.vaultId,
      requiresAccountSwitchWipe: await _webDavRequiresWipe(identity),
      folderExists: target.folderExists,
      manifestMissingWithFiles: target.manifestMissingWithFiles,
      manifestRecoveredFromPrev: target.manifestRecoveredFromPrev,
      quotaKnown: target.quotaKnown,
      quotaUsedBytes: target.quotaUsedBytes,
      quotaAvailableBytes: target.quotaAvailableBytes,
    );
  }

  /// Totale quota uso+disponibile saturato: valori legacy/enormi non
  /// devono traboccare in negativo (l'ingestione è già cappata nel
  /// client, questo copre stato persistito e backend).
  static int _saturatingQuotaTotal(int used, int available) {
    const max = 9223372036854775807;
    if (used < 0) used = 0;
    if (available < 0) available = 0;
    return used > max - available ? max : used + available;
  }

  static bool _isValidWebDavUsername(String u) =>
      u.isNotEmpty &&
      u != '.' &&
      u != '..' &&
      !u.contains('/') &&
      !u.contains(r'\') &&
      // Colon (separatore Basic) e bidi/invisibili: stessa regola
      // del client, rifiutati prima di dialog/probe.
      !hasForbiddenWebDavUsernameRunes(u);

  /// Validazione dell'input PRIMA di qualsiasi probe di rete: URL,
  /// username, password, cartella richiesta e — per un path DAV
  /// preciso — username nel path e cartella effettiva. Senza, le
  /// credenziali partirebbero verso un percorso di un altro utente o
  /// una cartella invalida e l'errore arriverebbe solo dopo il probe
  /// (alimentando anche il contatore anti brute-force).
  void _validateWebDavConnectInput({
    required String url,
    required String username,
    required String password,
    required String folder,
  }) {
    final String cleaned;
    try {
      cleaned = cleanServerUrl(url, allowHttpOutsideLocalAllowlist: true);
    } on ServerUrlException {
      throw const WebDavException(WebDavErrorKind.invalidConfig);
    }
    if (!_isValidWebDavUsername(username.trim()) ||
        password.isEmpty ||
        !isValidWebDavFolderName(folder)) {
      throw const WebDavException(WebDavErrorKind.invalidConfig);
    }
    final segments = Uri.parse(cleaned).pathSegments
        .where((e) => e.isNotEmpty)
        .toList();
    // Il bound è i+1: il path legacy remote.php/webdav/<cartella> ha
    // solo 3 segmenti e con i+3 non veniva mai raggiunto, così una
    // cartella effettiva invalida arrivava al probe di rete.
    for (var i = 0; i + 1 < segments.length; i++) {
      if (segments[i] != 'remote.php') continue;
      if (i + 3 < segments.length &&
          segments[i + 1] == 'dav' &&
          segments[i + 2] == 'files') {
        if (segments[i + 3] != username.trim()) {
          throw const WebDavException(WebDavErrorKind.invalidConfig);
        }
        // Cartella effettiva del path preciso (se presente).
        if (segments.length > i + 4 &&
            !isValidWebDavFolderName(segments.last)) {
          throw const WebDavException(WebDavErrorKind.invalidConfig);
        }
        break;
      }
      if (segments[i + 1] == 'webdav') {
        if (segments.length > i + 2 &&
            !isValidWebDavFolderName(segments.last)) {
          throw const WebDavException(WebDavErrorKind.invalidConfig);
        }
        break;
      }
    }
  }

  /// Validazione pre-dialog e pre-distruttiva: cartella effettiva e
  /// username nel path DAV devono essere validi e coerenti PRIMA di
  /// mostrare conferme e prima di wipe/salvataggio. Un path preciso
  /// con username diverso o cartella effettiva invalida (controlli
  /// bidi, punto finale, troppo lunga) è invalidConfig, mai un
  /// collegamento a sorpresa su un'altra identità.
  void _validateWebDavTarget(
    WebDavResolvedTarget target,
    StoredWebDavCredentials credentials,
  ) {
    final username = credentials.username.trim();
    if (!credentials.isUsable ||
        !_isValidWebDavUsername(username) ||
        !isValidWebDavFolderName(target.folder) ||
        !isValidWebDavFolderName(credentials.folder)) {
      throw const WebDavException(WebDavErrorKind.invalidConfig);
    }
    final segments = Uri.parse(target.url).pathSegments
        .where((e) => e.isNotEmpty)
        .toList();
    for (var i = 0; i + 3 < segments.length; i++) {
      if (segments[i] == 'remote.php' &&
          segments[i + 1] == 'dav' &&
          segments[i + 2] == 'files') {
        if (segments[i + 3] != username) {
          throw const WebDavException(WebDavErrorKind.invalidConfig);
        }
        break;
      }
    }
  }

  /// Stato locale bloccato (corrotto/futuro/parziale) di una delle
  /// identità candidate, controllato PRIMA di qualsiasi probe: le
  /// credenziali non devono partire e un errore di rete/auth non
  /// deve mascherare il blocco locale né sottrarre il dialog di
  /// recupero. L'identità risolta è sempre una delle candidate
  /// ([webDavUrlCandidates] + cartella derivata come in risoluzione),
  /// ma quale verrà scelta lo decide solo il probe: fail-closed, un
  /// candidato bloccato ferma tutto e il recupero azzera solo il suo
  /// stato. Uno stato sano di un altro candidato non blocca nulla.
  Future<({StoredWebDavCredentials credentials, WebDavConnectError error})?>
  _blockedWebDavCandidateState({
    required String url,
    required String username,
    required String folder,
  }) async {
    for (final candidate in webDavUrlCandidates(
      url,
      username,
      folder: folder,
      // Forma soltanto: su http fuori allowlist decide il gate
      // subito dopo, col motivo specifico della restrizione.
      allowHttpOutsideLocalAllowlist: true,
    )) {
      final credentials = StoredWebDavCredentials(
        url: candidate,
        username: username.trim(),
        appPassword: '',
        folder: webDavFolderForCandidateUrl(candidate),
      ).normalized();
      try {
        final webDavState = await WebDavStateStore.forCredentials(
          credentials,
          dao: _syncMetaDao,
        ).load();
        if (webDavState.hasPartialHistory) {
          return (
            credentials: credentials,
            error: WebDavConnectError.localStateInconsistent,
          );
        }
      } on FormatException {
        return (
          credentials: credentials,
          error: WebDavConnectError.localStateUnreadable,
        );
      }
    }
    return null;
  }

  /// Anteprima di collegamento in sola lettura: discovery Nextcloud/
  /// generica, capacità, quota, conteggi, mismatch. Non tocca dati
  /// locali né remoti e non salva credenziali. Lancia [WebDavException]
  /// tipizzato (401 = credenziali, conservate nei campi del form).
  Future<WebDavConnectPreview> previewWebDavConnection({
    required String url,
    required String username,
    required String password,
    String folder = 'Scripta',
  }) async {
    await initialized;
    _validateWebDavConnectInput(
      url: url,
      username: username,
      password: password,
      folder: folder,
    );
    // Stato locale delle identità candidate prima del probe: zero
    // richieste (e nessun prompt LAN) se è bloccato.
    final blocked = await _blockedWebDavCandidateState(
      url: url,
      username: username,
      folder: folder,
    );
    if (blocked != null) throw WebDavConnectException(blocked.error);
    // Anteprima interattiva come il collegamento: gate LAN prima di
    // qualsiasi probe, stesso errore tipizzato di connectWebDav.
    final gate = await _localNetworkGate(interactive: true, url: url);
    if (!_gateAllowed(gate)) {
      throw WebDavConnectException(_webDavGateError(gate));
    }
    final target = await resolveWebDavTarget(
      url: url,
      username: username,
      password: password,
      folder: folder,
      httpClientFactory: _webDavHttpClientFactory,
      allowHttpOutsideLocalAllowlist: () => !state.restrictHttpToLocalNetwork,
    );
    final credentials = StoredWebDavCredentials(
      url: target.url,
      username: username.trim(),
      appPassword: password,
      folder: target.folder,
    );
    _validateWebDavTarget(target, credentials);
    return _buildWebDavPreview(target, credentials);
  }

  /// Collega la cartella WebDAV e avvia il primo sync.
  ///
  /// Fasi: risoluzione+anteprima -> conferma anteprima (obbligatoria se
  /// dati su entrambi i lati, vault diverso o HTTP LAN; senza callback
  /// in quei casi si annulla) -> conferma wipe se identità diversa ->
  /// salvataggio bundle atomico + trasporto persistito -> primo giro.
  /// Ritorna true se il collegamento è attivo; l'esito del primo sync è
  /// in [SyncConfig.lastSyncMessageKind] (come il login backend).
  /// Annullamento = dati e sessione precedente intatti.
  ///
  /// [confirmStateRecovery]: stato locale bloccato (corrotto/futuro/
  /// incoerente) scoperto in anteprima per QUESTA identità. True =
  /// l'utente ha confermato il reset del solo stato base locale e il
  /// collegamento prosegue con una nuova anteprima; false = annulla
  /// senza toccare nulla. Senza callback il blocco resta un errore
  /// tipizzato, mai un reset automatico.
  Future<bool> connectWebDav({
    required String url,
    required String username,
    required String password,
    String folder = 'Scripta',
    Future<bool> Function(WebDavConnectPreview preview)? confirmPreview,
    AccountSwitchConfirmation? confirmAccountSwitch,
    Future<bool> Function(WebDavConnectError error)? confirmStateRecovery,
  }) async {
    await initialized;
    if (!mounted) return false;
    final generation = ++_sessionGeneration;
    final transition = _beginTransition();
    final wasAuthenticated = state.isAuthenticated;
    // Blocco auth della sessione WebDAV precedente: un reconnect con
    // password sbagliata (o gate negato) che lascia la vecchia
    // sessione intatta deve preservarlo, non azzerarlo.
    final wasWebDavAuthBlocked = state.isWebDav && _webDavAuthBlocked;
    state = state.copyWith(
      isSyncing: true,
      lastError: () => null,
      lastSyncMessageReason: () => null,
    );
    var destructiveStarted = false;
    // Identità a cui appartiene un eventuale blocco di recupero:
    // se la vecchia sessione resta attiva e il blocco è di un'altra
    // identità, l'errore non deve offrire il reset sulla base attiva.
    String? recoveryErrorIdentity;
    try {
      _validateWebDavConnectInput(
        url: url,
        username: username,
        password: password,
        folder: folder,
      );
      // Stato locale delle identità candidate PRIMA di gate LAN e
      // probe: credenziali mai inviate verso un collegamento che lo
      // stato locale bloccherebbe, e il dialog di recupero non viene
      // mascherato da un errore di rete/auth. Con conferma si azzera
      // solo lo stato del candidato bloccato e si prosegue; senza
      // callback resta l'errore tipizzato, mai un reset automatico.
      final blockedCandidate = await _blockedWebDavCandidateState(
        url: url,
        username: username,
        folder: folder,
      );
      if (blockedCandidate != null) {
        recoveryErrorIdentity = _webDavIdentity(blockedCandidate.credentials);
        if (confirmStateRecovery == null) {
          throw WebDavConnectException(blockedCandidate.error);
        }
        if (!_isCurrentSession(generation)) return false;
        if (!await confirmStateRecovery(blockedCandidate.error)) {
          _abortWebDavConnect(generation, wasAuthenticated);
          return false;
        }
        if (!_isCurrentSession(generation)) return false;
        await _withSessionWriteLock(() async {
          if (!_isCurrentSession(generation)) return;
          await WebDavStateStore.forCredentials(
            blockedCandidate.credentials,
            dao: _syncMetaDao,
          ).reset();
        });
        if (!_isCurrentSession(generation)) return false;
      }
      // Come il login backend: server WebDAV in LAN su Android 17
      // richiede il permesso di rete locale, chiesto ora che
      // l'utente sta collegando esplicitamente.
      final gate = await _localNetworkGate(interactive: true, url: url);
      if (!_gateAllowed(gate)) {
        throw WebDavConnectException(_webDavGateError(gate));
      }
      if (!_isCurrentSession(generation)) return false;
      final target = await resolveWebDavTarget(
        url: url,
        username: username,
        password: password,
        folder: folder,
        httpClientFactory: _webDavHttpClientFactory,
        allowHttpOutsideLocalAllowlist: () => !state.restrictHttpToLocalNetwork,
      );
      if (!_isCurrentSession(generation)) return false;
      final credentials = StoredWebDavCredentials(
        url: target.url,
        username: username.trim(),
        appPassword: normalizeWebDavAppPassword(password),
        folder: target.folder,
      ).normalized();
      _validateWebDavTarget(target, credentials);
      recoveryErrorIdentity = _webDavIdentity(credentials);
      late WebDavConnectPreview preview;
      try {
        preview = await _buildWebDavPreview(target, credentials);
      } on WebDavConnectException catch (e) {
        // Stato locale bloccato per questa identità (tipico
        // ricollegamento dopo disconnessione con stato corrotto):
        // senza conferma esplicita di recupero si annulla senza
        // toccare nulla; con conferma si azzera SOLO lo stato base
        // di questa identità e si ricostruisce l'anteprima, che
        // resta soggetta alle sue conferme. Una sola volta: un
        // secondo blocco è un errore, non un loop di reset.
        if (!e.error.requiresStateRecovery || confirmStateRecovery == null) {
          rethrow;
        }
        if (!_isCurrentSession(generation)) return false;
        if (!await confirmStateRecovery(e.error)) {
          _abortWebDavConnect(generation, wasAuthenticated);
          return false;
        }
        if (!_isCurrentSession(generation)) return false;
        await _withSessionWriteLock(() async {
          if (!_isCurrentSession(generation)) return;
          await WebDavStateStore.forCredentials(
            credentials,
            dao: _syncMetaDao,
          ).reset();
        });
        if (!_isCurrentSession(generation)) return false;
        preview = await _buildWebDavPreview(target, credentials);
      }
      if (!_isCurrentSession(generation)) return false;
      if (preview.manifestMissingWithFiles) {
        throw const WebDavConnectException(
          WebDavConnectError.manifestMissingWithFiles,
        );
      }
      if (confirmPreview != null) {
        if (!await confirmPreview(preview)) {
          _abortWebDavConnect(generation, wasAuthenticated);
          return false;
        }
      } else if (preview.requiresConfirmation) {
        _abortWebDavConnect(
          generation,
          wasAuthenticated,
          connectError: WebDavConnectError.confirmationRequired,
        );
        return false;
      }
      if (!_isCurrentSession(generation)) return false;

      final identity = _webDavIdentity(credentials);
      final applied = await _withSessionWriteLock(() async {
        if (!_isCurrentSession(generation)) return false;
        // Riverifica pre-distruttiva, subito prima di wipe/salvataggio.
        _validateWebDavTarget(target, credentials);
        // Ri-gate restrizione: riattivarla durante probe, anteprima
        // o conferme non deve completare collegamento, salvataggio
        // o wipe verso http fuori allowlist. Errore tipizzato dello
        // switch, dati e sessione precedente intatti (il throw esce
        // prima di destructiveStarted).
        _throwIfHttpBlockedBySetting(target.url);
        if (preview.requiresAccountSwitchWipe) {
          final counts = await _localDataCounts();
          if (!_isCurrentSession(generation)) return false;
          if (counts.total > 0 || counts.unsynced > 0) {
            final confirmed =
                confirmAccountSwitch != null &&
                await confirmAccountSwitch(counts);
            if (!_isCurrentSession(generation)) return false;
            if (!confirmed) return false;
          }
          // Ri-gate ripetuto subito dopo la conferma (e i conteggi):
          // il dialog resta aperto a piacere, e riattivare la
          // restrizione in quella finestra non deve far partire
          // wipe o salvataggio. Ancora prima di destructiveStarted,
          // quindi sessione precedente intatta e watchdog riavviato
          // dal catch.
          _throwIfHttpBlockedBySetting(target.url);
          destructiveStarted = true;
          // Solo reset account: i tombstone locali (puliti o dirty)
          // NON vengono reinseriti né propagati sulla nuova identità:
          // una cancellazione dell'account precedente non deve
          // uccidere entità omonime del nuovo vault. Il dialog di
          // conferma dichiara già la perdita (dirty = non
          // sincronizzate). Stessa identità: nessun wipe, intatti.
          await _resetForAccountSwitch(identity);
        }
        if (!_isCurrentSession(generation)) return false;
        destructiveStarted = true;
        // Switch: pump del vecchio trasporto invalidata, sessione
        // backend chiusa (solo backend: il bundle WebDAV è quello
        // nuovo), poi salvataggio bundle. Un trasporto alla volta.
        _ref.read(attachmentTransferServiceProvider).invalidate();
        await _stampCurrentAccountIdentity();
        await _clearAuthCredentials();
        await _secureStorage.saveWebDavCredentials(credentials);
        await _syncMetaDao.setAccountIdentity(identity);
        await _persistTransport(SyncTransport.webdav);
        _clearFullResyncGate(resetDeletionWindow: true);
        _webDavAuthBlocked = false;
        // Switch diretto senza logout/disconnect: come il login,
        // payload settings della vecchia identità scartato a
        // ridosso del cambio stato. Ricollegamento alla stessa
        // identità WebDAV: nessun discard.
        final identitySwitch =
            wasAuthenticated &&
            (!state.isWebDav || _activeWebDavIdentity != identity);
        _activeWebDavIdentity = identity;
        _webDavVaultAdoptionApproved = preview.vaultMismatch;
        if (!mounted) return false;
        if (identitySwitch) {
          _ref.read(settingsProvider.notifier).discardPendingPush();
        }
        state = state.copyWith(
          transport: SyncTransport.webdav,
          serverUrl: '',
          username: () => credentials.username,
          webdavFolder: () => credentials.folder,
          webdavHost: () => preview.host,
          webdavIsUnencryptedHttp: preview.isUnencryptedHttp,
          webdavErrorKind: () => null,
          webdavConnectError: () => null,
          isAuthenticated: true,
          isOnline: true,
          isSyncing: false,
          quotaKnown: preview.quotaKnown,
          storageUsageBytes: preview.quotaUsedBytes ?? 0,
          storageQuotaBytes:
              preview.quotaUsedBytes != null &&
                  preview.quotaAvailableBytes != null
              ? _saturatingQuotaTotal(
                  preview.quotaUsedBytes!,
                  preview.quotaAvailableBytes!,
                )
              : 0,
          quotaUsageKnown: preview.quotaUsedBytes != null,
          quotaTotalKnown:
              preview.quotaUsedBytes != null &&
              preview.quotaAvailableBytes != null,
          storageAvailableBytes: () => preview.quotaAvailableBytes,
          quotaExceeded: false,
          lastError: () => null,
          lastSyncMessage: () => null,
          lastSyncMessageKind: () =>
              _secureStorage.isWebDavCredentialsMemoryOnly
              ? SyncMessageKind.warning
              : null,
          lastSyncMessageReason: () =>
              _secureStorage.isWebDavCredentialsMemoryOnly
              ? SyncMessageReason.memoryOnly
              : null,
        );
        unawaited(_persistQuotaExceeded(false));
        _rememberOnline(true);
        return true;
      });
      if (!applied) {
        if (_isCurrentSession(generation)) {
          _abortWebDavConnect(
            generation,
            wasAuthenticated && !destructiveStarted,
          );
        }
        return false;
      }
      _endTransition(transition, drain: false);
      _startConnectivityWatchdog();
      // Primo giro = drain della transizione: se si accoda dietro un
      // giro stale che poi fallisce, va servito comunque.
      await triggerSync(fromTransitionDrain: true);
      return _isCurrentSession(generation) &&
          state.isWebDav &&
          state.isAuthenticated;
    } catch (e) {
      if (_isCurrentSession(generation)) {
        final authError =
            e is WebDavException &&
            (e.kind == WebDavErrorKind.authentication ||
                e.kind == WebDavErrorKind.forbidden);
        if (authError) {
          // Sessione vecchia intatta: preserva il blocco precedente.
          // Distruttivo già iniziato: la nuova identità è bloccata.
          _webDavAuthBlocked = destructiveStarted || wasWebDavAuthBlocked;
        }
        state = state.copyWith(
          isSyncing: false,
          isOnline: destructiveStarted ? true : state.isOnline,
          webdavErrorKind: () => e is WebDavException ? e.kind : null,
          webdavConnectError: () =>
              e is WebDavConnectException &&
                  !(e.error.requiresStateRecovery &&
                      wasAuthenticated &&
                      !destructiveStarted &&
                      recoveryErrorIdentity != _activeWebDavIdentity)
              ? e.error
              : null,
          lastError: () => null,
          lastSyncMessage: () => null,
          lastSyncMessageKind: () => SyncMessageKind.error,
          lastSyncMessageReason: () => authError
              ? SyncMessageReason.auth
              : e is WebDavConnectException &&
                    e.error == WebDavConnectError.localNetworkPermissionDenied
              ? SyncMessageReason.localNetworkPermission
              : e is WebDavConnectException &&
                    e.error == WebDavConnectError.httpBlockedBySetting
              ? SyncMessageReason.httpBlockedBySetting
              : e is WebDavException && e.kind == WebDavErrorKind.quotaExceeded
              ? SyncMessageReason.quota
              : null,
        );
        if (wasAuthenticated && !destructiveStarted) {
          _startConnectivityWatchdog();
        }
      }
      return false;
    } finally {
      _endTransition(transition);
    }
  }

  void _abortWebDavConnect(
    int generation,
    bool restartWatchdog, {
    WebDavConnectError? connectError,
  }) {
    if (!_isCurrentSession(generation) || !mounted) return;
    state = state.copyWith(
      isSyncing: false,
      webdavConnectError: () => connectError,
      lastError: () => null,
      lastSyncMessage: () => null,
      lastSyncMessageKind: () => SyncMessageKind.warning,
      lastSyncMessageReason: () =>
          connectError == null ? SyncMessageReason.cancelled : null,
    );
    if (restartWatchdog) _startConnectivityWatchdog();
  }

  /// Errore di rimozione credenziali in disconnessione: messaggio
  /// tipizzato (retry) e watchdog riavviato se la sessione è ancora
  /// autenticata — la connessione resta attiva, non è un logout
  /// silenzioso né una sync che riparte da sola (il drain della
  /// transizione è assorbito, `drain: false`).
  bool _reportDisconnectFailed() {
    if (mounted) {
      state = state.copyWith(
        isSyncing: false,
        lastError: () => null,
        lastSyncMessage: () => null,
        lastSyncMessageKind: () => SyncMessageKind.error,
        lastSyncMessageReason: () => SyncMessageReason.disconnectFailed,
      );
      if (state.isAuthenticated) _startConnectivityWatchdog();
    }
    return false;
  }

  /// Disconnette WebDAV: note intatte ovunque, Scripta dimentica solo
  /// le credenziali (e lo stato base resta segmentato per un eventuale
  /// ricollegamento alla stessa identità). Se il trasporto attivo è il
  /// backend, rimuove solo il bundle inattivo senza disturbare la
  /// sessione corrente. Ritorna false se la rimozione delle
  /// credenziali fallisce: sessione intatta, messaggio tipizzato,
  /// watchdog riavviato — mai un'eccezione che lascia la UI appesa.
  Future<bool> disconnectWebDav() async {
    await initialized;
    if (!state.isWebDav) {
      try {
        await _secureStorage.clearWebDavCredentials();
      } catch (_) {
        return _reportDisconnectFailed();
      }
      return true;
    }
    final generation = ++_sessionGeneration;
    final transition = _beginTransition();
    try {
      _ref.read(settingsProvider.notifier).discardPendingPush();
      _inactivityTimer?.cancel();
      _noteSwitchDebounceTimer?.cancel();
      _folderStructureDebounceTimer?.cancel();
      _noteMutationDebounceTimer?.cancel();
      _stopConnectivityWatchdog();
      _ref.read(attachmentTransferServiceProvider).invalidate();
      _clearFullResyncGate(resetDeletionWindow: true);
      try {
        await _withSessionWriteLock(() async {
          if (_sessionGeneration != generation) return;
          await _secureStorage.clearWebDavCredentials();
        });
      } catch (_) {
        // Delete fallita: credenziali ancora presenti, sessione
        // ancora autenticata. Se una transizione più recente ha
        // preso il controllo, è lei a decidere stato e watchdog.
        if (_isCurrentSession(generation)) {
          return _reportDisconnectFailed();
        }
        return false;
      }
      if (!_isCurrentSession(generation)) return false;
      await SessionStateService.clear();
      _webDavAuthBlocked = false;
      _activeWebDavIdentity = null;
      state = state.copyWith(
        isAuthenticated: false,
        isSyncing: false,
        username: () => null,
        webdavFolder: () => null,
        webdavHost: () => null,
        webdavIsUnencryptedHttp: false,
        webdavErrorKind: () => null,
        webdavConnectError: () => null,
        lastSyncMessage: () => null,
        lastSyncMessageKind: () => null,
        lastSyncMessageReason: () => null,
        lastError: () => null,
        quotaExceeded: false,
        quotaKnown: false,
        storageUsageBytes: 0,
        storageQuotaBytes: 0,
        quotaUsageKnown: false,
        quotaTotalKnown: false,
        storageAvailableBytes: () => null,
      );
      await _persistQuotaExceeded(false);
      return true;
    } finally {
      _endTransition(transition, drain: false);
    }
  }

  /// Recupero esplicito da un blocco di integrità dello stato
  /// ([WebDavConnectError.requiresStateRecovery]): azzera SOLO lo
  /// stato base/identità sync locale della connessione WebDAV
  /// attiva — mai note, allegati o tombstone locali, mai dati
  /// remoti — e riparte con un giro manuale come primo sync verso
  /// l'identità remota corrente. La guardia cancellazioni di massa
  /// resta attiva su quel giro (finestra cumulativa intatta;
  /// un'eventuale accettazione precedente viene scartata, perché
  /// copriva eliminazioni pianificate con la vecchia base).
  ///
  /// Da chiamare solo dopo conferma esplicita dell'utente (dialog
  /// UI): qui non si chiede nulla e senza connessione WebDAV attiva,
  /// con un giro in volo o in transizione non si tocca nulla. Anche
  /// l'errore corrente viene riverificato (qui e dentro il lock):
  /// se il blocco si è risolto mentre il dialog era aperto, la base
  /// sana non viene azzerata.
  /// Ritorna l'esito del giro di ripartenza; un fallimento del reset
  /// è un esito false con messaggio tipizzato, mai un'eccezione.
  Future<bool> resetWebDavSyncStateForRecovery() async {
    await initialized;
    if (!mounted ||
        !state.isWebDav ||
        !state.isAuthenticated ||
        !(state.webdavConnectError?.requiresStateRecovery ?? false) ||
        _inTransition ||
        state.isSyncing ||
        _roundsInFlight > 0) {
      return false;
    }
    final generation = _sessionGeneration;
    final transition = _beginTransition();
    var resetDone = false;
    try {
      final credentials = await _secureStorage.getWebDavCredentials();
      if (credentials == null ||
          !credentials.isUsable ||
          !_isCurrentSession(generation) ||
          _activeWebDavIdentity != _webDavIdentity(credentials)) {
        return false;
      }
      // Sotto il lock di sessione, come le scritture credenziali:
      // un disconnect/connect concorrente non deve interleaveare
      // con l'azzeramento. Riverifica identità dentro il lock.
      await _withSessionWriteLock(() async {
        if (!_isCurrentSession(generation) ||
            _activeWebDavIdentity != _webDavIdentity(credentials) ||
            !(state.webdavConnectError?.requiresStateRecovery ?? false)) {
          return;
        }
        await WebDavStateStore.forCredentials(
          credentials,
          dao: _syncMetaDao,
        ).reset();
        resetDone = true;
      });
      if (!resetDone || !_isCurrentSession(generation)) return false;
      // Nessuna adozione vault "già approvata" deve sopravvivere al
      // reset: il giro di ripartenza adotta l'identità remota
      // corrente perché la base è vuota, non per un via libera
      // precedente. Accettazione massa scartata, finestra no.
      _webDavVaultAdoptionApproved = false;
      _clearFullResyncGate();
      if (mounted) {
        state = state.copyWith(
          webdavErrorKind: () => null,
          webdavConnectError: () => null,
          lastError: () => null,
          lastSyncMessage: () => null,
          lastSyncMessageKind: () => null,
          lastSyncMessageReason: () => null,
        );
      }
    } catch (_) {
      // Reset fallito (DB/storage): stato e blocco restano com'erano,
      // l'azione di recupero resta disponibile per riprovare.
      if (_isCurrentSession(generation) && mounted) {
        state = state.copyWith(
          isSyncing: false,
          lastError: () => null,
          lastSyncMessage: () => null,
          lastSyncMessageKind: () => SyncMessageKind.error,
          lastSyncMessageReason: () => SyncMessageReason.localError,
        );
      }
      return false;
    } finally {
      // Drain assorbito: il giro manuale qui sotto copre anche i
      // trigger accodati durante la transizione.
      _endTransition(transition, drain: false);
    }
    if (!_isCurrentSession(generation) || !state.isAuthenticated) {
      return false;
    }
    // Primo sync verso l'identità remota corrente: manuale, così
    // sblocca anche un eventuale auth-blocked e il prompt LAN è
    // lecito. Guardia massa e conferme esistenti restano attive.
    return triggerSync(manual: true);
  }

  Future<void> setSyncOnAppLaunch(bool value) async {
    state = state.copyWith(syncOnAppLaunch: value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefLaunchSync, value);
  }

  Future<void> setSyncOnAppLifecycle(bool value) async {
    state = state.copyWith(syncOnAppLifecycle: value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefLifecycleSync, value);
  }

  Future<void> setSyncOnNoteSwitch(bool value) async {
    state = state.copyWith(syncOnNoteSwitch: value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefNoteSwitchSync, value);
    // Immediately cancel any debounce timer already in flight so a disabled
    // toggle can't still trigger a sync moments later.
    if (!value) {
      _noteSwitchDebounceTimer?.cancel();
    }
  }

  Future<void> setSyncOnInactivity(bool value) async {
    state = state.copyWith(syncOnInactivity: value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefInactivitySync, value);
    if (!value) {
      _inactivityTimer?.cancel();
    }
  }

  Future<void> setInactivitySeconds(int seconds) async {
    final clamped = seconds.clamp(10, 300);
    state = state.copyWith(inactivitySeconds: clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_prefInactivitySeconds, clamped);
  }

  /// Attiva/disattiva la sincronizzazione del posizionamento. Riattivandola,
  /// il prossimo giro invia l'ordine locale corrente (l'impronta viene
  /// invalidata): le modifiche fatte mentre era disattivata non si perdono.
  Future<void> setSyncOrdering(bool value) async {
    // Reset in corso: il toggle non cambia (vedi
    // [_orderingResetInProgress]); a reset finito torna azionabile.
    if (_orderingResetInProgress) return;
    state = state.copyWith(syncOrdering: value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefSyncOrdering, value);
    if (value) {
      _orderingSnapshot = '';
      unawaited(triggerSync(manual: false));
    }
  }

  /// Attiva/disattiva la restrizione http alla rete locale. La
  /// conferma con avvisi rossi è della UI: qui si persiste e basta,
  /// in entrambe le direzioni. Riattivarla con una sessione http
  /// fuori allowlist attiva NON la cancella: il gate ferma ogni rete
  /// verso quel server con errore esplicito finché resta attiva. Lo
  /// stato cambia subito (sincrono): è ciò che ferma anche un giro
  /// già in corso, via callback per-richiesta dei client.
  ///
  /// Persistenza fallita (setBool false o eccezione, dopo un
  /// retry immediato — la scrittura è idempotente): fail-closed e
  /// MAI silenziosa. Restituisce false così la UI mostra un errore
  /// localizzato in entrambe le direzioni: una disattivazione non
  /// persistita viene annullata in sessione (lo switch controllato
  /// torna su, nessun opt-in che al riavvio sparirebbe in
  /// silenzio); una riattivazione non persistita resta attiva in
  /// sessione — mai riaprire il chiaro per un errore di scrittura —
  /// ma l'utente sa che al riavvio potrebbe tornare il valore su
  /// disco e può riprovare.
  Future<bool> setRestrictHttpToLocalNetwork(bool value) async {
    // Anche durante l'init: stato subito (ferma le nuove richieste
    // via callback) e flag perché l'init non lo sovrascriva con la
    // pref letta prima del toggle.
    _restrictHttpToggled = true;
    state = state.copyWith(restrictHttpToLocalNetwork: value);
    var persisted = false;
    for (var attempt = 0; attempt < 2 && !persisted; attempt++) {
      try {
        final writer = _restrictHttpPreferenceWriter;
        if (writer != null) {
          persisted = await writer(value);
        } else {
          final prefs = await SharedPreferences.getInstance();
          persisted = await prefs.setBool(
            _prefRestrictHttpToLocalNetwork,
            value,
          );
        }
      } catch (_) {
        persisted = false;
      }
    }
    if (!persisted && !value && mounted && !state.restrictHttpToLocalNetwork) {
      state = state.copyWith(restrictHttpToLocalNetwork: true);
    }
    // Ricalcolo avviso non cifrato della connessione WebDAV esistente:
    // vale sempre, in entrambe le direzioni del toggle (a restrizione
    // riattivata la rete si ferma, ma l'avviso sulla connessione
    // configurata resta; a restrizione spenta deve comparire anche
    // se il flag era stato calcolato a restrizione attiva). Solo se
    // la connessione attiva è ancora quella letta dalle credenziali.
    if (!mounted || !state.isWebDav || !state.isAuthenticated) {
      return persisted;
    }
    try {
      final credentials = await _secureStorage.getWebDavCredentials();
      if (!mounted ||
          credentials == null ||
          !state.isWebDav ||
          !state.isAuthenticated ||
          Uri.tryParse(credentials.url)?.host != state.webdavHost) {
        return persisted;
      }
      state = state.copyWith(
        webdavIsUnencryptedHttp: isUnencryptedHttpServerUrl(
          credentials.url,
          allowHttpOutsideLocalAllowlist: true,
        ),
      );
    } catch (_) {
      // Avviso best-effort: un errore di lettura credenziali non
      // deve far fallire il toggle.
    }
    return persisted;
  }

  /// Notifica una modifica locale di posizionamento (ordine cartelle, criteri
  /// di ordinamento o ordine manuale delle note). Il confronto con
  /// l'impronta avviene in [triggerSync]; qui serve solo a non aspettare il
  /// prossimo trigger di sync.
  void onOrderingChanged() {
    if (!state.isAuthenticated || !state.syncOrdering) return;
    _orderingDebounceTimer?.cancel();
    _orderingDebounceTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted && state.syncOrdering) {
        unawaited(triggerSync(manual: false));
      }
    });
  }

  /// Called whenever note contents change to reset inactivity debounce timer
  void notifyEditorActivity() {
    if (!state.isAuthenticated || !state.syncOnInactivity) return;

    _inactivityTimer?.cancel();
    _inactivityTimer = Timer(Duration(seconds: state.inactivitySeconds), () {
      // Re-check the toggle at execution time too: it may have been
      // disabled after the timer was scheduled but before it fired.
      // Se una sync è già in corso, triggerSync() accoda un giro di
      // recupero invece di perdere la richiesta (vedi _resyncRequested).
      if (mounted && state.syncOnInactivity) {
        unawaited(triggerSync(manual: false));
      }
    });
  }

  /// Hook for note change / editor close (debounced by 600ms to avoid bursts during rapid navigation)
  void onNoteChangedOrClosed() {
    if (!state.isAuthenticated || !state.syncOnNoteSwitch) return;

    _noteSwitchDebounceTimer?.cancel();
    _noteSwitchDebounceTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted && state.syncOnNoteSwitch) {
        unawaited(triggerSync(manual: false));
      }
    });
  }

  /// Hook for folder structure changes (new folder, move, rename, delete) so
  /// they reach the backend promptly without waiting for an unrelated note
  /// edit to trigger a sync. Chiamato internamente da [FolderNotifier] dopo
  /// OGNI mutazione strutturale (inclusa la cancellazione, che nella
  /// generazione precedente non lo invocava affatto).
  void _onNoteMutationCommitted() {
    if (!state.isAuthenticated) return;

    // Pin, preferiti, metadati, cancellazione e duplicazione non passano né
    // dall'editor né dal cambio nota: senza un trigger dedicato resterebbero
    // locali fino al prossimo evento casuale (pausa app, sync manuale...).
    // Il debounce accorpa più toggle ravvicinati in una sola sync.
    _noteMutationDebounceTimer?.cancel();
    _noteMutationDebounceTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted && state.isAuthenticated) {
        unawaited(triggerSync(manual: false));
      }
    });
  }

  void onFolderStructureChanged() {
    if (!state.isAuthenticated) return;

    _folderStructureDebounceTimer?.cancel();
    _folderStructureDebounceTimer = Timer(
      const Duration(milliseconds: 600),
      () {
        if (!mounted) return;
        unawaited(() async {
          // La UI aggiorna lo stato in modo sincrono ma la scrittura SQLite è
          // accodata: senza questa attesa la sync può leggere `dirty` prima
          // che la nuova cartella/rinomina sia davvero persistita.
          await _ref.read(folderProvider.notifier).flushPendingWrites();
          if (mounted) await triggerSync(manual: false);
        }());
      },
    );
  }

  /// Hook for app lifecycle (pause / exit)
  void onAppPaused() {
    // Ferma il poll periodico di connettività mentre l'app è in background:
    // senza questo, il watchdog continuerebbe a contattare l'endpoint di
    // health ogni `_connectivityPollInterval` anche a finestra minimizzata
    // (rilevante soprattutto su desktop, dove l'isolate Dart resta vivo),
    // sprecando rete/batteria senza alcun beneficio percepibile dall'utente.
    _stopConnectivityWatchdog();
    // Invia subito eventuali impostazioni di aspetto ancora in debounce (vedi
    // SettingsNotifier.flushRemotePush), prima che l'app possa essere chiusa.
    _ref.read(settingsProvider.notifier).flushRemotePush();
    if (state.syncOnAppLifecycle) {
      unawaited(
        triggerSync(manual: false),
      ); // no-op se non autenticati; accoda se già in corso
    }
  }

  /// Hook for app resuming to the foreground: re-validates connectivity
  /// immediately so the status indicator doesn't show stale information
  /// after the device was asleep, on a different network, etc.
  void onAppResumed() {
    if (!state.isAuthenticated) return;
    // Il watchdog va riattivato anche se una sync è ancora in corso: altrimenti
    // il polling resterebbe fermo fino al prossimo login/resume. Il controllo
    // immediato, invece, si salta per non sovrapporre un health check alla sync.
    if (!state.isSyncing) {
      unawaited(checkConnection(manual: false));
    }
    // Resume = trigger naturale per le impostazioni deferred (es.
    // permesso LAN concesso nelle impostazioni di sistema mentre
    // l'app era in background): il gate del push resta non
    // interattivo, nessun prompt e nessun timer se ancora negato.
    _ref.read(settingsProvider.notifier).flushRemotePush();
    // Riavvia il poll periodico messo in pausa da onAppPaused (annulla
    // internamente eventuali timer residui, quindi è sicuro anche se non
    // era mai stato fermato).
    _startConnectivityWatchdog();
  }

  /// Posizioni manuali delle cartelle attive (solo quelle con un ordine
  /// esplicito: 0 = nessun ordine, in coda alfabetica).
  Future<Map<String, int>> _exportFolderPositions() async {
    final rows = await _foldersDao.getActive();
    return {
      for (final row in rows)
        if (row.orderIndex > 0) row.id: row.orderIndex,
    };
  }

  /// Blob completo di posizionamento: ordine cartelle + ordinamenti delle note.
  Future<Map<String, dynamic>> _exportOrdering() async {
    final notes = _ref.read(notesProvider.notifier).exportOrdering();
    return {
      'folders': await _exportFolderPositions(),
      'sort_modes': notes['sort_modes'] ?? const <String, String>{},
      'folder_orders': notes['folder_orders'] ?? const <String, List<String>>{},
    };
  }

  /// Serializzazione canonica (chiavi ordinate) per confrontare due blob senza
  /// dipendere dall'ordine di inserimento delle mappe.
  static Object? _canonicalOrderingValue(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((k) => k.toString()).toList()..sort();
      return {for (final key in keys) key: _canonicalOrderingValue(value[key])};
    }
    if (value is List) return value.map(_canonicalOrderingValue).toList();
    return value;
  }

  static String _encodeOrdering(Map<String, dynamic> data) =>
      jsonEncode(_canonicalOrderingValue(data));

  Future<void> _persistOrderingState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefOrderingSnapshot, _orderingSnapshot);
      await prefs.setInt(_prefOrderingVersion, _orderingVersion);
    } catch (_) {
      // Best effort: al peggio il prossimo avvio rimanda il blob una volta.
    }
  }

  Future<void> _persistQuotaExceeded(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefQuotaExceeded, value);
    } catch (_) {}
  }

  /// Applica un blob di posizionamento: azzera le posizioni delle cartelle non
  /// elencate (così un reset remoto libera anche le posizioni locali) e
  /// sostituisce criteri/ordini delle note. Restituisce true se qualcosa è
  /// cambiato.
  Future<bool> _applyOrdering(Map<String, dynamic> data) async {
    final positions = <String, int>{};
    final rawFolders = data['folders'];
    if (rawFolders is Map) {
      rawFolders.forEach((key, value) {
        if (key is String && value is num && value.isFinite) {
          final index = value.toInt();
          if (index > 0 && index <= 0x7fffffff) positions[key] = index;
        }
      });
    }

    final rows = await _foldersDao.getActive();
    final updates = <String, int>{};
    for (final row in rows) {
      final wanted = positions[row.id] ?? 0;
      if (row.orderIndex != wanted) updates[row.id] = wanted;
    }
    if (updates.isNotEmpty) await _foldersDao.setOrderIndexes(updates);

    final notesChanged = await _ref
        .read(notesProvider.notifier)
        .applyOrdering(data);
    return updates.isNotEmpty || notesChanged;
  }

  /// Azzera il posizionamento dell'account: il server svuota il blob e
  /// incrementa la versione, gli altri dispositivi lo applicano alla sync
  /// successiva. Localmente si azzerano subito cartelle, criteri e ordini.
  /// Un solo reset alla volta e toggle congelato per tutta la durata
  /// (vedi [_orderingResetInProgress]).
  Future<bool> resetOrdering() async {
    if (_orderingResetInProgress) return false;
    _orderingResetInProgress = true;
    try {
      return await _resetOrdering();
    } finally {
      _orderingResetInProgress = false;
    }
  }

  Future<bool> _resetOrdering() async {
    if (!state.isAuthenticated) return false;
    if (state.isWebDav) {
      // Toggle posizionamento spento: il giro NON pubblicherebbe il
      // blob vuoto (ordering escluso dal piano), quindi azzerare
      // localmente e dichiarare successo sarebbe falso. Nessuna
      // mutazione locale, nessuna rete: la UI chiede di riattivarlo.
      if (!state.syncOrdering) return false;
      // Ordering nel manifest: azzera localmente e lascia che il giro
      // pubblichi il blob vuoto con versione incrementata dal planner.
      // Come nel ramo backend, validazione URL e gate LAN vengono
      // PRIMA dell'azzeramento locale: un URL salvato invalido o un
      // gate negato non devono lasciare il posizionamento locale
      // azzerato senza pubblicazione. Un errore DAO/refresh è un
      // esito false, non un'eccezione per la UI (che altrimenti
      // resterebbe col flag busy appeso).
      final generation = _sessionGeneration;
      try {
        final credentials = await _secureStorage.getWebDavCredentials();
        if (credentials == null ||
            _inTransition ||
            !_isCurrentSession(generation) ||
            !state.isAuthenticated ||
            !state.isWebDav ||
            !state.syncOrdering) {
          return false;
        }
        // Validazione PRIMA del confronto identità, come in
        // _checkWebDavConnection: _webDavIdentity canonicalizza
        // l'URL e su un URL salvato invalido lancerebbe, finendo
        // nel catch generico senza motivo invalidUrl in card.
        // Anche isUsable prima dell'azzeramento: un bundle con
        // password vuota non pubblicherebbe mai il blob vuoto.
        final urlProblem = _savedUrlProblem(credentials.url);
        if (urlProblem != null) {
          if (_isCurrentSession(generation) && !_inTransition) {
            _reportInvalidSavedUrl(urlProblem);
          }
          return false;
        }
        if (!credentials.isUsable) {
          if (_isCurrentSession(generation) && !_inTransition && mounted) {
            state = state.copyWith(
              webdavErrorKind: () => WebDavErrorKind.invalidConfig,
              webdavConnectError: () => null,
              lastError: () => null,
              lastSyncMessage: () => null,
              lastSyncMessageKind: () => SyncMessageKind.error,
              lastSyncMessageReason: () => SyncMessageReason.auth,
            );
          }
          return false;
        }
        if (_activeWebDavIdentity != _webDavIdentity(credentials)) {
          return false;
        }
        final gate = await _localNetworkGate(
          interactive: true,
          url: credentials.url,
        );
        if (!_gateAllowed(gate)) {
          if (_isCurrentSession(generation) && !_inTransition && mounted) {
            _reportGateBlocked(gate);
          }
          return false;
        }
        // Riverifica dopo il gate: switch, disconnect o toggle
        // spento nella finestra del prompt = nessuna mutazione.
        if (!mounted ||
            _inTransition ||
            !_isCurrentSession(generation) ||
            !state.isAuthenticated ||
            !state.isWebDav ||
            !state.syncOrdering ||
            _activeWebDavIdentity != _webDavIdentity(credentials)) {
          return false;
        }
        final changed = await _applyOrdering(const {});
        _orderingSnapshot = '';
        if (changed) {
          await _ref.read(folderProvider.notifier).refreshFromDb();
        }
        return await triggerSync();
      } catch (_) {
        return false;
      }
    }
    final generation = _sessionGeneration;
    final serverUrl = state.serverUrl;

    // URL salvato invalido prima del gate: nessun prompt, motivo
    // invalidUrl, nessun azzeramento locale.
    final urlProblem = _savedUrlProblem(serverUrl);
    if (urlProblem != null) {
      if (_isCurrentSession(generation) && !_inTransition) {
        _reportInvalidSavedUrl(urlProblem);
      }
      return false;
    }
    // Azione esplicita: gate LAN interattivo. Negato = nessuna
    // richiesta e nessun azzeramento locale.
    final gate = await _localNetworkGate(interactive: true, url: serverUrl);
    if (!_gateAllowed(gate)) {
      if (_isCurrentSession(generation) && !_inTransition && mounted) {
        _reportGateBlocked(gate);
      }
      return false;
    }
    // Riverifica sincrona dopo il gate, prima della richiesta:
    // _authorizedRequest cattura la generazione CORRENTE, quindi uno
    // switch durante il prompt (anche verso un altro account sullo
    // stesso server, dove il binding token↔URL non distingue)
    // farebbe partire il reset come nuova identità; il controllo
    // dopo la risposta arriverebbe a mutazione remota avvenuta.
    if (!mounted ||
        _inTransition ||
        !_isCurrentSession(generation) ||
        !state.isAuthenticated ||
        state.isWebDav ||
        serverUrl != state.serverUrl) {
      return false;
    }
    try {
      final version = await _authorizedRequest(
        expectedServerUrl: serverUrl,
        (token) => _withNetworkRetry(
          () => _apiService.resetOrdering(baseUrl: serverUrl, token: token),
        ),
      );
      if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
        return false;
      }

      return await _withSessionWriteLock(() async {
        if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
          return false;
        }
        final changed = await _applyOrdering(const {});
        _orderingVersion = version;
        _orderingSnapshot = _encodeOrdering(await _exportOrdering());
        await _persistOrderingState();
        if (changed) {
          await _ref.read(folderProvider.notifier).refreshFromDb();
        }
        return true;
      });
    } catch (e) {
      await _handleRequestError(e, generation, serverUrl);
      return false;
    }
  }

  FolderChangeDto _toFolderDto(FolderRow r) => FolderChangeDto(
    id: r.id,
    name: r.name,
    parentId: r.parentId,
    updatedAt: r.updatedAt,
    deletedAt: r.deletedAt,
  );

  NoteChangeDto _toNoteDto(NoteRow r) => NoteChangeDto(
    id: r.id,
    title: r.title,
    content: r.content,
    folderId: r.folderId,
    isFavorite: r.isFavorite,
    isPinned: r.isPinned,
    orderIndex: r.orderIndex,
    createdAt: r.createdAt,
    updatedAt: r.updatedAt,
    deletedAt: r.deletedAt,
  );

  AttachmentChangeDto _toAttachmentDto(AttachmentRow r) => AttachmentChangeDto(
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

  /// Riga remota: il blob è già sul server, quindi `upload_state = 0`.
  AttachmentRow _fromAttachmentDto(AttachmentChangeDto d) => AttachmentRow(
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
    uploadState: 0,
  );

  FolderRow _fromFolderDto(FolderChangeDto d) => FolderRow(
    id: d.id,
    name: d.name,
    parentId: d.parentId,
    isExpanded: true, // valore di default: applyRemoteLWW preserva quello locale se già presente
    updatedAt: d.updatedAt,
    deletedAt: d.deletedAt,
  );

  NoteRow _fromNoteDto(NoteChangeDto d) => NoteRow(
    id: d.id,
    title: d.title,
    content: d.content,
    folderId: d.folderId,
    isFavorite: d.isFavorite,
    isPinned: d.isPinned,
    orderIndex: d.orderIndex,
    createdAt: d.createdAt > 0 ? d.createdAt : d.updatedAt,
    updatedAt: d.updatedAt,
    deletedAt: d.deletedAt,
  );

  /// Sincronizza cartelle e note bidirezionalmente con il server
  /// (Last-Write-Wins), interamente ID-based.
  ///
  /// Protocollo (speculare a SyncHandler.Sync nel backend):
  ///  1. Legge dal DB locale le righe `dirty = 1` (modifiche locali non
  ///     ancora confermate). NON confronta più `updated_at` col cursore:
  ///     erano due orologi diversi (client vs server) e con clock skew si
  ///     perdevano modifiche o si rispedivano righe inutilmente.
  ///  2. Le invia con POST /api/v1/sync insieme al cursore (`server_time`
  ///     dell'ultima sync riuscita, usato dal server solo per la pull).
  ///  3. Applica la risposta del server (le note PRIMA di `markSynced`, così
  ///     una riga pushata e scartata in LWW genera la copia di conflitto
  ///     DATA-02), poi segna pulite le righe inviate non ri-modificate.
  ///  4. Con `full_resync` elimina le righe pulite sconosciute al server;
  ///     elimina sempre i tombstone locali già confermati.
  ///  5. Salva `server_time` come nuovo cursore SOLO a sync completata: su
  ///     qualunque errore (incluso il 422 con record rifiutati) il cursore
  ///     resta invariato.
  /// [manual] vero = azione esplicita dell'utente (pulsante/shortcut/
  /// collegamento): è l'unica che sblocca un auth-blocked WebDAV per un
  /// nuovo tentativo. I trigger automatici interni passano false e con
  /// credenziali rifiutate non partono né si accodano.
  Future<bool> triggerSync({
    bool manual = true,
    bool fromTransitionDrain = false,
  }) async {
    // Transizione di identità: nessun giro parte con le vecchie
    // credenziali sotto la nuova generazione (nemmeno manuale: non
    // deve sbloccare un auth-blocked della vecchia identità). Si
    // accoda e viene servito a transizione chiusa.
    if (_inTransition) {
      _resyncRequested = true;
      _resyncQueuedDuringTransition = true;
      if (manual) _resyncQueuedManual = true;
      return false;
    }
    // Giro già in volo (anche stale, con isSyncing azzerato da uno
    // switch): mai due round concorrenti sugli stessi dati, la
    // richiesta si accoda e viene servita a giro finito, come
    // manuale se era manuale. Un automatico auth-blocked non si
    // accoda nemmeno qui.
    if (_roundsInFlight > 0 || state.isSyncing) {
      if (state.isWebDav && _webDavAuthBlocked && !manual) return false;
      if (!state.isAuthenticated) return false;
      _resyncRequested = true;
      if (manual) _resyncQueuedManual = true;
      if (fromTransitionDrain) _drainQueuedBehindRound = true;
      return false;
    }
    // Auth-blocked: l'automatico non parte; il manuale parte ma NON
    // azzera il blocco qui — lo azzera il round solo dopo gate LAN
    // superato e credenziali lette, al tentativo effettivo. Un
    // manuale fermato dal gate lascia il blocco intatto.
    if (state.isWebDav && _webDavAuthBlocked && !manual) return false;
    // GUARDIA ATOMICA: controllo e impostazione di `isSyncing` avvengono nello
    // stesso blocco sincrono, PRIMA di qualunque `await`. Prima il flag veniva
    // impostato dopo flush + letture DB + lettura del token: due trigger quasi
    // simultanei (es. cambio nota + lifecycle) passavano entrambi la guardia e
    // avviavano due sync concorrenti sugli stessi dati.
    if (!state.isAuthenticated) return false;
    // Questo giro leggerà ORA le righe dirty: copre ogni richiesta precedente.
    // Il flag torna a true solo se un trigger arriva mentre si sincronizza.
    _resyncRequested = false;
    _resyncQueuedManual = false;
    _drainQueuedBehindRound = false;
    final triggerId = ++_syncTriggerId;
    _roundsInFlight++;
    _markSyncStarted();

    var ok = false;
    try {
      ok = await _runSyncGuarded(manual: manual);

      // Giri di recupero: una richiesta arrivata durante la sync (modifiche
      // fatte dopo la lettura delle righe dirty) viene servita subito, ma
      // solo dopo un giro riuscito (se la rete è giù non ha senso insistere:
      // ci pensano i trigger e il watchdog di connettività) e al massimo
      // [_maxFollowUpRounds] volte di fila. Un accodato manuale viene
      // servito come manuale: sblocca un auth-blocked nato nel giro
      // appena finito.
      for (var round = 0; round < _maxFollowUpRounds; round++) {
        if (!ok ||
            !_resyncRequested ||
            !mounted ||
            !state.isAuthenticated ||
            _inTransition) {
          break;
        }
        // Auth-blocked nato nel giro appena finito: solo un accodato
        // manuale lo ritenta (il blocco si azzera nel round, dopo
        // gate e credenziali, non qui).
        if (state.isWebDav && _webDavAuthBlocked && !_resyncQueuedManual) {
          break;
        }
        final queuedManual = _resyncQueuedManual;
        _resyncRequested = false;
        _resyncQueuedManual = false;
        _drainQueuedBehindRound = false;
        _markSyncStarted();
        ok = await _runSyncGuarded(manual: manual || queuedManual);
      }
      return ok;
    } finally {
      _roundsInFlight--;
      // Rete di sicurezza: qualunque uscita (anche eccezione inattesa) deve
      // riportare isSyncing a false, altrimenti la sync resterebbe bloccata.
      // In transizione isSyncing appartiene allo switch: un giro
      // vecchio che finisce ora non deve azzerarlo (aprirebbe la
      // finestra al trigger automatico con vecchie credenziali).
      if (mounted &&
          _syncTriggerId == triggerId &&
          state.isSyncing &&
          !_inTransition) {
        state = state.copyWith(isSyncing: false);
      }
      // Sync manuale riuscita = trigger naturale per le impostazioni
      // aspetto rimaste deferred (es. gate LAN negato): riprova ora
      // che il gate è stato superato, senza timer di retry.
      if (ok && manual && mounted && state.isAuthenticated) {
        _ref.read(settingsProvider.notifier).flushRemotePush();
      }
      // Accodato non servito dai giri di recupero: un MANUALE va
      // servito una volta anche se il giro precedente è fallito (è
      // una richiesta esplicita, non un recupero automatico) o se i
      // giri di recupero sono esauriti; un drain di transizione va
      // servito dopo un fallimento del giro stale. I flag si
      // azzerano prima del rilancio: nessuna doppia esecuzione e
      // nessun loop senza nuove richieste. In transizione ci pensa
      // il drain di chiusura.
      if (_resyncRequested &&
          (_resyncQueuedManual || (!ok && _drainQueuedBehindRound)) &&
          !_inTransition &&
          mounted &&
          state.isAuthenticated) {
        final queuedManual = _resyncQueuedManual;
        final queuedDrain = _drainQueuedBehindRound;
        _resyncRequested = false;
        _resyncQueuedManual = false;
        _drainQueuedBehindRound = false;
        unawaited(
          Future<void>.microtask(
            () => triggerSync(
              manual: queuedManual,
              fromTransitionDrain: queuedDrain,
            ),
          ),
        );
      } else if (!state.isAuthenticated) {
        _resyncRequested = false;
        _resyncQueuedManual = false;
        _drainQueuedBehindRound = false;
      } else if (!ok &&
          _resyncRequested &&
          !_resyncQueuedManual &&
          !_drainQueuedBehindRound &&
          !_resyncQueuedDuringTransition) {
        // Automatico accodato dietro un giro fallito: non si insiste
        // (ci pensano trigger/watchdog) e soprattutto non resta
        // appeso a farsi servire da una transizione successiva sotto
        // un'altra identità. Manuale/drain/accodato durante la
        // transizione restano intatti sopra.
        _resyncRequested = false;
      } else if (ok &&
          _resyncRequested &&
          !_resyncQueuedManual &&
          !_drainQueuedBehindRound &&
          !_inTransition) {
        // Automatico rimasto dopo un giro riuscito: i giri di
        // recupero lo hanno già avuto in mano e non lo hanno servito
        // (auth-blocked nato nel giro, o follow-up esauriti). Come
        // sopra non resta appeso a farsi servire da una transizione
        // successiva; un manuale accodato non passa di qui.
        _resyncRequested = false;
        _resyncQueuedDuringTransition = false;
      }
    }
  }

  /// Imposta lo stato "sincronizzazione in corso". Sempre SINCRONO (nessun
  /// `await` tra il controllo di `isSyncing` e questa chiamata), così due
  /// trigger quasi simultanei non possono passare entrambi la guardia.
  void _markSyncStarted() {
    state = state.copyWith(
      isSyncing: true,
      webdavErrorKind: () => null,
      webdavConnectError: () => null,
      lastError: () => null,
      lastSyncMessage: () => null,
      lastSyncMessageKind: () => SyncMessageKind.info,
      lastSyncMessageReason: () => null,
    );
  }

  /// Esegue [_runSync] garantendo che nessuna eccezione sfugga: `triggerSync`
  /// viene spesso lanciata da un Timer senza `await`, dove un errore non
  /// gestito diventerebbe un'eccezione asincrona non catturata. Gli errori
  /// attesi (rete, HTTP, database) sono già gestiti dentro [_runSync]; qui
  /// finisce solo ciò che sfugge (es. keystore di sistema illeggibile durante
  /// la lettura del token).
  Future<bool> _runSyncGuarded({required bool manual}) async {
    final generation = _sessionGeneration;
    final wasWebDav = state.isWebDav;
    final serverUrl = state.serverUrl;
    try {
      // URL attivo catturato ora (WebDAV: dalle credenziali salvate):
      // validato PRIMA del gate, così un URL legacy/corrotto
      // classificato LAN non fa comparire il prompt e riporta
      // invalidUrl invece di un errore generico. Credenziali WebDAV
      // assenti: le gestisce il round (invalidConfig), non è un URL.
      final activeUrl = wasWebDav
          ? (await _secureStorage.getWebDavCredentials())?.url ?? ''
          : serverUrl;
      if (!wasWebDav || activeUrl.isNotEmpty) {
        final urlProblem = _savedUrlProblem(activeUrl);
        if (urlProblem != null) {
          if (_isCurrentSession(generation) && !_inTransition && mounted) {
            _reportInvalidSavedUrl(urlProblem);
            state = state.copyWith(isSyncing: false);
          }
          return false;
        }
      }
      // Riverifica prima del gate: la lettura delle credenziali
      // WebDAV è un await, e uno switch in quella finestra non deve
      // far comparire il prompt per l'URL della vecchia identità
      // (nessuna rete partirebbe comunque, grazie alla riverifica
      // dopo il gate: qui si evita solo il prompt stale).
      if (!mounted ||
          _inTransition ||
          !_isCurrentSession(generation) ||
          state.isWebDav != wasWebDav ||
          (!wasWebDav && serverUrl != state.serverUrl)) {
        return false;
      }
      // Sessione LAN già collegata prima di questa versione (o permesso
      // revocato): senza il permesso il giro resterebbe in timeout.
      // Gate unico sull'URL attivo, una volta per giro: manuale =
      // prompt; automatico = solo controllo e messaggio esplicito,
      // mai un prompt a sorpresa. Negato = nessuna rete e
      // auth-blocked NON azzerato (non c'è stato tentativo).
      final gate = await _localNetworkGate(
        interactive: manual,
        url: activeUrl.isEmpty ? null : activeUrl,
      );
      if (!_gateAllowed(gate)) {
        if (_isCurrentSession(generation) && !_inTransition && mounted) {
          _reportGateBlocked(gate);
          state = state.copyWith(isSyncing: false);
        }
        return false;
      }
      // Riverifica dopo il gate: uno switch nella finestra non deve
      // far partire il trasporto corrente (né azzerare l'auth-blocked
      // della nuova identità con un manuale della vecchia).
      if (!mounted ||
          _inTransition ||
          !_isCurrentSession(generation) ||
          state.isWebDav != wasWebDav ||
          (!wasWebDav && serverUrl != state.serverUrl)) {
        return false;
      }
      return wasWebDav
          ? await _runWebDavRound(manual: manual)
          : await _runSync();
    } catch (e, st) {
      debugPrint('SyncNotifier: errore imprevisto durante la sync: $e\n$st');
      if (_isCurrentSession(generation)) {
        state = state.copyWith(
          isSyncing: false,
          lastError: () => e.toString(),
          lastSyncMessage: () => null,
          lastSyncMessageKind: () => SyncMessageKind.error,
          lastSyncMessageReason: () => SyncMessageReason.internalError,
        );
      }
      return false;
    }
  }

  /// Controlli di plausibilità sulla risposta, PRIMA di applicare alcunché
  /// (caps, markSynced, LWW, ordering, cursore): se la risposta è anomala,
  /// lo stato locale resta esattamente com'era e il cursore non avanza.
  ///
  /// SEC-05: `server_time` non può regredire sotto il cursore inviato né
  /// stare oltre [_serverTimeMaxFutureMs] nel futuro.
  ///
  /// DATA-04/SEC-06: un `full_resync` che eliminerebbe più di metà delle
  /// righe pulite locali di una categoria (o più di
  /// [_fullResyncMaxDeleteAbsolute] in totale) richiede conferma esplicita
  /// ([acceptPendingFullResync]). Le righe appena pushate contano come
  /// pulite: `markSynced` le renderebbe cancellabili da questo stesso giro
  /// se il server non le elencasse. Le righe dirty non pushate sopravvivono
  /// a `deleteCleanNotIn` e non contano. Gli allegati contano solo se la
  /// risposta contiene la chiave (altrimenti non vengono toccati).
  ///
  /// Solo le righe remote ATTIVE contano come «presenti sul server»: un
  /// tombstone remoto elimina la riga locale attiva quanto la sua assenza
  /// (review-02 P2-1), quindi elencare tutto come cancellato non aggira
  /// la guardia. Le eliminazioni di giri sotto soglia si sommano inoltre
  /// nella finestra cumulativa [_FullResyncDeletionWindow], così una
  /// sequenza di giri al 50% non svuota la libreria senza conferma.
  /// Residuo dichiarato: un DELTA con tombstone di massa non passa da
  /// questa guardia (sono cancellazioni esplicite del protocollo, non uno
  /// stato completo anomalo); resta il comportamento preesistente.
  Future<void> _guardSyncResponse({
    required SyncResponse response,
    required int cursor,
    required String serverUrl,
    required List<FolderRow> dirtyFolders,
    required List<NoteRow> dirtyNotes,
    required List<AttachmentRow> dirtyAttachments,
  }) async {
    if (response.serverTime < cursor) {
      throw const SyncApiException(
        'Il server ha restituito un cursore di sincronizzazione precedente '
            'a quello inviato: risposta rifiutata, dati locali conservati.',
        502,
        [],
        'server_time_regression',
      );
    }
    if (response.serverTime >
        DateTime.now().millisecondsSinceEpoch + _serverTimeMaxFutureMs) {
      throw const SyncApiException(
        'Il server ha restituito un orario troppo nel futuro: risposta '
            'rifiutata, dati locali conservati. Controlla l\'orologio del '
            'dispositivo e del server.',
        502,
        [],
        'server_time_future',
      );
    }

    if (!response.fullResync) {
      // Il server è tornato a risposte normali: nessun blocco pendente.
      _clearFullResyncGate();
      return;
    }

    // Impronta di una riga locale attiva: lega l'accettazione alla
    // versione mostrata (P1-3), non solo al suo id.
    String fingerprint(List<Object?> fields) =>
        sha256.convert(utf8.encode(jsonEncode(fields))).toString();

    ({int toDelete, int clean, Map<String, String> deletions}) category(
      Map<String, String> activeFingerprints,
      Set<String> dirtyIds,
      Set<String> pushedActiveIds,
      Set<String> serverActiveIds,
    ) {
      final effectiveClean = activeFingerprints.keys.toSet()
        ..removeAll(dirtyIds)
        ..addAll(pushedActiveIds.intersection(activeFingerprints.keys.toSet()));
      final deletions = <String, String>{
        for (final id in effectiveClean)
          if (!serverActiveIds.contains(id)) id: activeFingerprints[id]!,
      };
      return (
        toDelete: deletions.length,
        clean: effectiveClean.length,
        deletions: deletions,
      );
    }

    final notes = category(
      {
        for (final row in await _notesDao.getActive())
          row.id: fingerprint([
            row.title,
            row.content,
            row.folderId,
            row.isFavorite,
            row.isPinned,
            row.orderIndex,
            row.createdAt,
            row.updatedAt,
          ]),
      },
      {for (final row in await _notesDao.listDirty()) row.id},
      {
        for (final row in dirtyNotes)
          if (row.deletedAt == null) row.id,
      },
      // Solo attive: un tombstone remoto è un'eliminazione effettiva.
      {
        for (final row in response.notes)
          if (row.deletedAt == null) row.id,
      },
    );
    final folders = category(
      {
        for (final row in await _foldersDao.getActive())
          row.id: fingerprint([row.name, row.parentId, row.updatedAt]),
      },
      {for (final row in await _foldersDao.listDirty()) row.id},
      {
        for (final row in dirtyFolders)
          if (row.deletedAt == null) row.id,
      },
      {
        for (final row in response.folders)
          if (row.deletedAt == null) row.id,
      },
    );
    final remoteAttachments = response.attachments;
    final attachments = remoteAttachments == null
        ? (toDelete: 0, clean: 0, deletions: const <String, String>{})
        : category(
            {
              for (final row in await _attachmentsDao.getAllActive())
                row.id: fingerprint([
                  row.name,
                  row.folderId,
                  row.kind,
                  row.mime,
                  row.sizeBytes,
                  row.sha256,
                  row.isFavorite,
                  row.isPinned,
                  row.createdAt,
                  row.updatedAt,
                ]),
            },
            {
              for (final row in await _attachmentsDao.getDirtyForPush()) row.id,
              for (final row in await _attachmentsDao.getPendingUploads())
                row.id,
            },
            {
              for (final row in dirtyAttachments)
                if (row.deletedAt == null) row.id,
            },
            {
              for (final row in remoteAttachments)
                if (row.deletedAt == null) row.id,
            },
          );

    final info = FullResyncConfirmation(
      notesToDelete: notes.toDelete,
      cleanNotes: notes.clean,
      foldersToDelete: folders.toDelete,
      cleanFolders: folders.clean,
      attachmentsToDelete: attachments.toDelete,
      cleanAttachments: attachments.clean,
      noteDeletions: notes.deletions,
      folderDeletions: folders.deletions,
      attachmentDeletions: attachments.deletions,
    );

    bool overFraction(
      ({int toDelete, int clean, Map<String, String> deletions}) c,
    ) => c.clean > 0 && c.toDelete > c.clean * _fullResyncMaxDeleteFraction;
    final blocked =
        overFraction(notes) ||
        overFraction(folders) ||
        overFraction(attachments) ||
        info.totalToDelete > _fullResyncMaxDeleteAbsolute ||
        _fullResyncCumulativeBlocked('notes', notes.clean, notes.toDelete) ||
        _fullResyncCumulativeBlocked(
          'folders',
          folders.clean,
          folders.toDelete,
        ) ||
        _fullResyncCumulativeBlocked(
          'attachments',
          attachments.clean,
          attachments.toDelete,
        );
    if (!blocked) {
      // Giro accettato esplicitamente e ora sotto soglia: le eliminazioni
      // confermate non entrano nella finestra cumulativa.
      final accepted = _fullResyncAccepted;
      if (accepted != null && accepted.coversDeletionsOf(info)) {
        _clearFullResyncGate(resetDeletionWindow: true);
        return;
      }
      // Giro sotto soglia: le sue eliminazioni entrano nella finestra
      // cumulativa, così il prossimo giro non riparte da zero. Anche
      // un'accettazione precedente è consumata: non deve restare valida
      // per un blocco futuro con lo stesso cursore.
      _recordFullResyncDeletions('notes', notes.clean, notes.toDelete);
      _recordFullResyncDeletions('folders', folders.clean, folders.toDelete);
      _recordFullResyncDeletions(
        'attachments',
        attachments.clean,
        attachments.toDelete,
      );
      _clearFullResyncGate();
      return;
    }

    // Accettazione esplicita dell'utente: valida una volta sola, per lo
    // stesso server e lo stesso cursore del blocco, e solo se elimina
    // righe già mostrate in quella conferma e non modificate da allora
    // (P1-3). Altrimenti è scaduta e si ri-blocca con i nuovi conteggi.
    final accepted = _fullResyncAccepted;
    if (accepted != null &&
        accepted.coversDeletionsOf(info) &&
        _fullResyncAcceptedCursor == cursor &&
        _normalizedServerUrl(_fullResyncAcceptedServerUrl ?? '') ==
            _normalizedServerUrl(serverUrl)) {
      _clearFullResyncGate(resetDeletionWindow: true);
      return;
    }
    _fullResyncAccepted = null;
    _fullResyncAcceptedCursor = null;
    _fullResyncAcceptedServerUrl = null;
    _pendingFullResync = info;
    // Nessun giro di recupero automatico: riprovare senza conferma
    // riprodurrebbe lo stesso blocco (e un nuovo push) in loop.
    _resyncRequested = false;
    throw SyncApiException(
      'Sincronizzazione sospesa: il server dichiara un archivio molto più '
          'piccolo di quello locale e applicarlo eliminerebbe '
          '${info.notesToDelete} note, ${info.foldersToDelete} cartelle e '
          '${info.attachmentsToDelete} allegati da questo dispositivo. '
          'Dati locali conservati: conferma richiesta nelle impostazioni.',
      502,
      const [],
      'full_resync_confirmation_required',
    );
  }

  /// Vero se le eliminazioni di questo giro, sommate a quelle già
  /// applicate nella finestra cumulativa della categoria, superano metà
  /// delle righe pulite esistenti all'inizio della finestra (o la soglia
  /// assoluta): è il bypass «un giro al 50% alla volta» di P2-1.
  bool _fullResyncCumulativeBlocked(String category, int clean, int toDelete) {
    if (toDelete == 0) return false;
    final now = DateTime.now();
    var window = _fullResyncWindows[category];
    if (window == null ||
        now.difference(window.startedAt) > _fullResyncWindow) {
      window = _FullResyncDeletionWindow(clean, now);
      _fullResyncWindows[category] = window;
      return false;
    }
    if (window.deleted == 0) {
      // Nessuna eliminazione ancora: la baseline segue la libreria attuale
      // e la finestra riparte da ora.
      window.baselineClean = clean;
      window.startedAt = now;
      return false;
    }
    final cumulative = window.deleted + toDelete;
    return cumulative > window.baselineClean * _fullResyncMaxDeleteFraction ||
        cumulative > _fullResyncMaxDeleteAbsolute;
  }

  /// Registra le eliminazioni di un giro sotto soglia nella finestra
  /// cumulativa della categoria.
  void _recordFullResyncDeletions(String category, int clean, int toDelete) {
    if (toDelete == 0) return;
    final now = DateTime.now();
    var window = _fullResyncWindows[category];
    if (window == null ||
        now.difference(window.startedAt) > _fullResyncWindow) {
      window = _FullResyncDeletionWindow(clean, now);
      _fullResyncWindows[category] = window;
    } else if (window.deleted == 0) {
      window.baselineClean = clean;
      window.startedAt = now;
    }
    window.deleted += toDelete;
  }

  /// Giro WebDAV separato dal round backend (design §3): scheletro
  /// comune trigger/guardie/backoff, rete+merge nel runner.
  /// 401/403: credenziali conservate, stop senza retry. Errori
  /// transitori: retry dell'intero giro (idempotente per costruzione)
  /// con backoff e Retry-After, entro il budget esistente.
  Future<bool> _runWebDavRound({required bool manual}) async {
    final generation = _sessionGeneration;
    if (_inTransition) return false;
    final credentials = await _secureStorage.getWebDavCredentials();
    if (credentials == null || !credentials.isUsable) {
      if (_isCurrentSession(generation) && !_inTransition && mounted) {
        state = state.copyWith(
          isAuthenticated: false,
          isSyncing: false,
          webdavErrorKind: () => WebDavErrorKind.invalidConfig,
          webdavConnectError: () => null,
          lastError: () => null,
          lastSyncMessage: () => null,
          lastSyncMessageKind: () => SyncMessageKind.error,
          lastSyncMessageReason: () => SyncMessageReason.auth,
        );
      }
      return false;
    }
    final identity = _webDavIdentity(credentials);
    // Identity-bound: credenziali non coincidenti con l'identità
    // attiva (finestra di switch, bundle residuo) non partono mai.
    if (_inTransition || _activeWebDavIdentity != identity) return false;

    await _ref.read(notesProvider.notifier).flushPendingSaves();
    await _ref.read(folderProvider.notifier).flushPendingWrites();
    if (!_isCurrentSession(generation) ||
        _inTransition ||
        _activeWebDavIdentity != identity) {
      return false;
    }

    var massConfirmedUsed = false;
    Future<bool?> confirmMassDeletion(WebDavMassDeletionGuard guard) async {
      final accepted = _fullResyncAccepted;
      // Conferma legata alle IMPRONTE mostrate, non ai conteggi: un
      // replan con righe diverse/modificate ri-blocca. Non si consuma
      // qui: il runner rivalida a ogni piano dello stesso giro; si
      // chiude a giro riuscito (_clearFullResyncGate sotto).
      if (accepted != null &&
          _fullResyncAcceptedServerUrl == identity &&
          accepted.coversDeletionsOf(
            FullResyncConfirmation(
              notesToDelete: guard.notesToDelete,
              cleanNotes: guard.cleanActiveNotes,
              foldersToDelete: guard.foldersToDelete,
              cleanFolders: guard.cleanActiveFolders,
              attachmentsToDelete: guard.attachmentsToDelete,
              cleanAttachments: guard.cleanActiveAttachments,
              noteDeletions: guard.noteDeletions,
              folderDeletions: guard.folderDeletions,
              attachmentDeletions: guard.attachmentDeletions,
            ),
          )) {
        massConfirmedUsed = true;
        return true;
      }
      final cumulativeBlocked =
          _fullResyncCumulativeBlocked(
            'notes',
            guard.cleanActiveNotes,
            guard.notesToDelete,
          ) ||
          _fullResyncCumulativeBlocked(
            'folders',
            guard.cleanActiveFolders,
            guard.foldersToDelete,
          ) ||
          _fullResyncCumulativeBlocked(
            'attachments',
            guard.cleanActiveAttachments,
            guard.attachmentsToDelete,
          );
      if (!guard.triggered && !cumulativeBlocked) return null;
      _fullResyncAccepted = null;
      _fullResyncAcceptedCursor = null;
      _fullResyncAcceptedServerUrl = null;
      _pendingFullResync = FullResyncConfirmation(
        notesToDelete: guard.notesToDelete,
        cleanNotes: guard.cleanActiveNotes,
        foldersToDelete: guard.foldersToDelete,
        cleanFolders: guard.cleanActiveFolders,
        attachmentsToDelete: guard.attachmentsToDelete,
        cleanAttachments: guard.cleanActiveAttachments,
        noteDeletions: guard.noteDeletions,
        folderDeletions: guard.folderDeletions,
        attachmentDeletions: guard.attachmentDeletions,
      );
      _resyncRequested = false;
      return false;
    }

    final allowVaultAdoption = _webDavVaultAdoptionApproved;
    _webDavVaultAdoptionApproved = false;
    final deviceId = await _webDavDeviceId();
    var waited = Duration.zero;

    for (var attempt = 1; attempt <= _maxRetryAttempts; attempt++) {
      if (!_isCurrentSession(generation)) return false;
      // Costruzione DENTRO il try: riattivare la restrizione tra
      // gate e costruzione la fa fallire con il motivo tipizzato
      // dello switch, che il catch sotto riporta come tale — fuori
      // dal try diventava internalError generico.
      WebDavClient? client;
      try {
        client = _makeWebDavClient(credentials);
        // Auth-blocked azzerato SOLO ora: gate LAN superato,
        // credenziali lette, client costruito e identità riverificata
        // dopo flush/deviceId, tentativo di rete imminente. Uno
        // switch in quella finestra non deve azzerare il blocco della
        // nuova identità; un manuale fermato prima (gate negato,
        // credenziali illeggibili, costruzione fallita) non deve
        // sbloccare i trigger automatici.
        if (_inTransition ||
            !_isCurrentSession(generation) ||
            _activeWebDavIdentity != identity ||
            !state.isWebDav ||
            !state.isAuthenticated) {
          return false;
        }
        if (manual) _webDavAuthBlocked = false;
        final runner = WebDavSyncRunner(
          client: client,
          credentials: credentials,
          foldersDao: _foldersDao,
          notesDao: _notesDao,
          attachmentsDao: _attachmentsDao,
          syncMetaDao: _syncMetaDao,
          attachmentStore: _ref.read(attachmentStoreProvider),
          hooks: WebDavRoundHooks(
            confirmMassDeletion: confirmMassDeletion,
            exportOrdering: _exportOrdering,
            applyOrdering: (data) async {
              final changed = await _applyOrdering(data);
              _orderingSnapshot = _encodeOrdering(await _exportOrdering());
              return changed;
            },
            syncOrdering: state.syncOrdering,
            deviceId: deviceId,
            isCurrent: () =>
                _isCurrentSession(generation) &&
                !_inTransition &&
                _activeWebDavIdentity == identity &&
                state.isWebDav &&
                state.isAuthenticated,
          ),
        );
        final result = await runner.run(allowVaultAdoption: allowVaultAdoption);
        if (!_isCurrentSession(generation) || !mounted) return false;

        if (!massConfirmedUsed) {
          _recordFullResyncDeletions(
            'notes',
            result.guard.cleanActiveNotes,
            result.guard.notesToDelete,
          );
          _recordFullResyncDeletions(
            'folders',
            result.guard.cleanActiveFolders,
            result.guard.foldersToDelete,
          );
          _recordFullResyncDeletions(
            'attachments',
            result.guard.cleanActiveAttachments,
            result.guard.attachmentsToDelete,
          );
        }
        _clearFullResyncGate(resetDeletionWindow: massConfirmedUsed);
        if (!_inTransition && _activeWebDavIdentity == identity) {
          _webDavAuthBlocked = false;
        }
        _networkSuccessCount++;

        // Ordering locale allineato allo stato base appena persistito.
        try {
          final webDavState = await WebDavStateStore.forCredentials(
            credentials,
            dao: _syncMetaDao,
          ).load();
          _orderingVersion = webDavState.ordering?.version ?? 0;
          _orderingSnapshot = _encodeOrdering(await _exportOrdering());
          await _persistOrderingState();
        } catch (_) {}

        if (result.applied > 0 || result.conflictCopyIds.isNotEmpty) {
          await _ref.read(folderProvider.notifier).refreshFromDb();
          await _ref.read(notesProvider.notifier).refreshFromDb();
          _attachmentBridge?.notifyChanged();
        } else if (result.pendingAttachmentIds.isNotEmpty) {
          _attachmentBridge?.notifyChanged();
        }

        final syncedAt = DateTime.now();
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(_prefLastSyncTime, syncedAt.millisecondsSinceEpoch);
        if (!_isCurrentSession(generation) || !mounted) return false;
        final wasQuotaExceeded = state.quotaExceeded;
        final quotaExceeded = result.quotaExceeded;
        final hasPending =
            result.pendingAttachmentIds.isNotEmpty ||
            result.blockedNoteIds.isNotEmpty ||
            result.blockedAttachmentIds.isNotEmpty;
        state = state.copyWith(
          isOnline: true,
          isSyncing: false,
          // Avviso sempre per la connessione esistente, anche a
          // restrizione riattivata (classificazione, non
          // autorizzazione).
          webdavIsUnencryptedHttp: isUnencryptedHttpServerUrl(
            credentials.url,
            allowHttpOutsideLocalAllowlist: true,
          ),
          webdavErrorKind: () => null,
          webdavConnectError: () => null,
          lastSyncTime: () => syncedAt,
          lastSyncMessage: () => null,
          lastSyncMessageKind: () => quotaExceeded || hasPending
              ? SyncMessageKind.warning
              : SyncMessageKind.success,
          lastSyncMessageReason: () => quotaExceeded
              ? SyncMessageReason.quota
              : hasPending
              ? SyncMessageReason.pending
              : null,
          lastError: () => null,
          quotaKnown: result.quotaKnown,
          storageUsageBytes: result.quotaUsedBytes ?? 0,
          storageQuotaBytes:
              result.quotaUsedBytes != null &&
                  result.quotaAvailableBytes != null
              ? _saturatingQuotaTotal(
                  result.quotaUsedBytes!,
                  result.quotaAvailableBytes!,
                )
              : 0,
          quotaUsageKnown: result.quotaUsedBytes != null,
          quotaTotalKnown:
              result.quotaUsedBytes != null &&
              result.quotaAvailableBytes != null,
          storageAvailableBytes: () => result.quotaAvailableBytes,
          quotaExceeded: quotaExceeded,
          quotaWarningTick: quotaExceeded && !wasQuotaExceeded
              ? state.quotaWarningTick + 1
              : state.quotaWarningTick,
        );
        if (quotaExceeded != wasQuotaExceeded) {
          await _persistQuotaExceeded(quotaExceeded);
        }
        _rememberOnline(true);
        // Upload in attesa e auto-download placeholder (stessa pump).
        if (mounted) {
          unawaited(_ref.read(attachmentTransferServiceProvider).pump());
        }
        return true;
      } on WebDavRoundCancelled {
        // Switch durante il giro: lo stato è della nuova identità.
        return false;
      } on WebDavMassDeletionBlocked {
        if (!_isCurrentSession(generation) || !mounted) return false;
        state = state.copyWith(
          isOnline: true,
          isSyncing: false,
          webdavErrorKind: () => null,
          webdavConnectError: () => null,
          lastError: () => null,
          // Conteggi in pendingFullResync: la UI li localizza, niente
          // testo italiano con numeri incorporati qui.
          lastSyncMessage: () => null,
          lastSyncMessageKind: () => SyncMessageKind.warning,
          lastSyncMessageReason: () => null,
        );
        _rememberOnline(true);
        return false;
      } catch (e) {
        if (!_isCurrentSession(generation)) return false;
        final retryable = e is WebDavException && e.retryable;
        if (retryable && attempt < _maxRetryAttempts) {
          var delay = _retryDelay * (1 << (attempt - 1));
          final hint = e.retryAfter;
          if (hint != null && hint > delay) delay = hint;
          if (waited + delay <= _retryBudget) {
            waited += delay;
            await _retryWait(delay);
            continue;
          }
        }
        if (!mounted) return false;
        final authError =
            e is WebDavException &&
            (e.kind == WebDavErrorKind.authentication ||
                e.kind == WebDavErrorKind.forbidden);
        if (authError) {
          _webDavAuthBlocked = true;
          _stopConnectivityWatchdog();
        }
        final quotaError =
            e is WebDavException && e.kind == WebDavErrorKind.quotaExceeded;
        // Restrizione riattivata a metà giro (guardia per-richiesta
        // del client): stesso esito del gate a inizio giro —
        // offline, motivo tipizzato, sessione conservata, nessun
        // retry.
        final httpBlocked =
            e is WebDavConnectException &&
            e.error == WebDavConnectError.httpBlockedBySetting;
        final responded =
            !httpBlocked &&
            (e is WebDavConnectException ||
                (e is WebDavException &&
                    e.kind != WebDavErrorKind.network &&
                    e.kind != WebDavErrorKind.timeout &&
                    e.kind != WebDavErrorKind.tls &&
                    e.kind != WebDavErrorKind.localError));
        final wasQuotaExceeded = state.quotaExceeded;
        state = state.copyWith(
          isOnline: responded ? true : false,
          isSyncing: false,
          quotaExceeded: quotaError ? true : state.quotaExceeded,
          quotaWarningTick: quotaError && !wasQuotaExceeded
              ? state.quotaWarningTick + 1
              : state.quotaWarningTick,
          webdavErrorKind: () => e is WebDavException ? e.kind : null,
          webdavConnectError: () =>
              e is WebDavConnectException ? e.error : null,
          lastError: () => null,
          lastSyncMessage: () => null,
          lastSyncMessageKind: () => SyncMessageKind.error,
          lastSyncMessageReason: () => authError
              ? SyncMessageReason.auth
              : httpBlocked
              ? SyncMessageReason.httpBlockedBySetting
              : quotaError
              ? SyncMessageReason.quota
              : null,
        );
        if (quotaError && !wasQuotaExceeded) {
          await _persistQuotaExceeded(true);
        }
        _rememberOnline(responded);
        return false;
      } finally {
        client?.close();
      }
    }
    return false;
  }

  Future<bool> _runSync() async {
    // Sessione e URL vanno catturati PRIMA di ogni await: se nel frattempo
    // l'utente cambia account, questa sync non deve applicare la risposta
    // della vecchia sessione al DB/alla UI della nuova.
    final generation = _sessionGeneration;
    final serverUrl = state.serverUrl;

    // Scrive il testo ancora in debounce (500 ms) e le mutazioni di cartelle
    // già accodate prima di leggere le righe dirty, così anche l'ultima
    // modifica rientra in questo giro.
    await _ref.read(notesProvider.notifier).flushPendingSaves();
    await _ref.read(folderProvider.notifier).flushPendingWrites();
    if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
      return false;
    }

    try {
      // Vero se _repairRejected ha modificato righe nel DB locale: lo stato in
      // memoria non lo sa, quindi serve rileggere dal DB a fine giro.
      var repaired = false;

      // Massimo 2 tentativi: il secondo solo dopo aver riparato i record
      // rifiutati dal server con 422.
      for (var attempt = 0; attempt < 2; attempt++) {
        if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
          return false;
        }

        final cursor = await _syncMetaDao.getSyncCursor();
        final dirtyFolders = await _foldersDao.listDirty();
        final dirtyNotes = await _notesDao.listDirty();
        // Allegati: la chiave `attachments` si invia SEMPRE (opt-in, anche
        // vuota), ma righe vere solo se il server ha già annunciato la
        // capability (contratto §7.2).
        final capsKnownBefore = serverSupportsAttachments;
        final dirtyAttachments = capsKnownBefore
            ? await _attachmentsDao.getDirtyForPush()
            : <AttachmentRow>[];
        // Blob locale di posizionamento: si invia solo se diverso dall'ultimo
        // stato confermato dal server. Il confronto è fatto su JSON canonico,
        // così l'ordine delle chiavi non produce falsi "sporchi".
        final orderingLocal = state.syncOrdering
            ? await _exportOrdering()
            : const <String, dynamic>{};
        final orderingJson = state.syncOrdering
            ? _encodeOrdering(orderingLocal)
            : '';
        final orderingPush =
            state.syncOrdering && orderingJson != _orderingSnapshot
            ? OrderingPush(baseVersion: _orderingVersion, data: orderingLocal)
            : null;
        if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
          return false;
        }

        // Y-13-A: con un upload grosso e un token che sembra scaduto, prima si
        // verifica il token (un 401 arriva dal catch esterno, come sempre).
        await _verifyTokenBeforeLargeUpload(dirtyNotes);
        if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
          return false;
        }

        final SyncResponse response;
        try {
          response = await _authorizedRequest(
            expectedServerUrl: serverUrl,
            (token) => _withNetworkRetry(
              () => _apiService.sync(
                baseUrl: serverUrl,
                token: token,
                lastSyncedAt: cursor,
                folders: dirtyFolders.map(_toFolderDto).toList(),
                notes: dirtyNotes.map(_toNoteDto).toList(),
                ordering: orderingPush,
                attachments: dirtyAttachments.map(_toAttachmentDto).toList(),
              ),
            ),
          );
        } on SyncApiException catch (e) {
          if (e.statusCode == 422 && e.rejected.isNotEmpty && attempt == 0) {
            if (!_isCurrentSession(generation) ||
                serverUrl != state.serverUrl) {
              return false;
            }
            // Il server ha annullato l'intero batch e NON ha restituito un
            // cursore: il nostro resta invariato. Si ripara il riferimento
            // non valido (cartella inesistente sul server) e si riprova.
            await _repairRejected(e.rejected);
            repaired = true;
            continue;
          }
          rethrow;
        }

        // La sessione può essere cambiata mentre la richiesta era in volo:
        // scartare la risposta è l'unico modo per non applicare i dati di un
        // account al DB dell'altro.
        if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
          return false;
        }

        // Tutte le scritture derivate dalla risposta avvengono sotto il lock
        // di sessione: il reset per cambio account non può cancellare il DB
        // nel mezzo, e ogni await ricontrolla la generazione per non applicare
        // dati della sessione precedente a quella nuova.
        final applied = await _withSessionWriteLock(() async {
          if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
            return false;
          }

          // DATA-04/SEC-05/SEC-06: plausibilità PRIMA di applicare alcunché
          // (caps, markSynced, LWW, ordering, cursore). Se scatta, nessuna
          // parte della risposta è stata applicata e il cursore è fermo.
          await _guardSyncResponse(
            response: response,
            cursor: cursor,
            serverUrl: serverUrl,
            dirtyFolders: dirtyFolders,
            dirtyNotes: dirtyNotes,
            dirtyAttachments: dirtyAttachments,
          );
          if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
            return false;
          }

          // Y-14: capability annunciate dal server in QUESTA risposta (assenti
          // = server senza caps: nessuna funzione opzionale).
          _rememberServerCaps(serverUrl, response.caps);
          // Capability appena scoperta con righe già pronte: nel giro appena
          // fatto non potevano partire, si pianifica un giro di recupero.
          if (!capsKnownBefore &&
              serverSupportsAttachments &&
              (await _attachmentsDao.getDirtyForPush()).isNotEmpty) {
            _resyncRequested = true;
          }

          // Ordine importante (review-02 P1-1): le NOTE si applicano PRIMA
          // di markSynced. La riga appena pushata e scartata dal server in
          // LWW è ancora `dirty` solo finché markSynced non la pulisce: è
          // quel flag che fa nascere la copia di conflitto DATA-02 nel DAO.
          // Con markSynced prima, l'eco remota più recente sovrascriveva la
          // versione locale in silenzio. Per cartelle/allegati (nessuna
          // copia di conflitto) resta l'ordine precedente.
          await _foldersDao.markSynced(dirtyFolders);
          await _attachmentsDao.markSynced(dirtyAttachments);

          if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
            return false;
          }

          await _foldersDao.applyRemoteLWWBatch(
            response.folders.map(_fromFolderDto).toList(),
          );
          // Eccezione all'ordine: l'ECO del push (stesso titolo/contenuto,
          // timestamp non più recente) si marca pulita prima, così una
          // normalizzazione del server a pari timestamp (metadati, clamp
          // dell'orologio) viene applicata come prima. markSynced confronta
          // l'intera riga spedita: una modifica durante il round-trip non
          // viene pulita e resta protetta dal ramo dirty del DAO.
          final pushedNotesById = {for (final row in dirtyNotes) row.id: row};
          final echoNotes = <NoteRow>[];
          for (final dto in response.notes) {
            final pushed = pushedNotesById[dto.id];
            if (pushed != null &&
                dto.updatedAt <= pushed.updatedAt &&
                dto.title == pushed.title &&
                dto.content == pushed.content &&
                dto.deletedAt == pushed.deletedAt) {
              echoNotes.add(pushed);
            }
          }
          await _notesDao.markSynced(echoNotes);
          final conflictCopyIds = await _notesDao
              .applyRemoteLWWBatchWithConflictCopyIds(
                response.notes.map(_fromNoteDto).toList(),
              );
          // Ora le righe pushate non ri-modificate e non sostituite dal
          // remoto diventano pulite; quelle sostituite lo sono già, e una
          // modifica avvenuta durante il round-trip resta dirty (il
          // confronto di markSynced è sull'intera riga spedita).
          await _notesDao.markSynced(dirtyNotes);
          // `null` = la risposta non conteneva la chiave (server senza la
          // funzione): non si tocca nulla, nemmeno con full_resync.
          final remoteAttachments = response.attachments;
          if (remoteAttachments != null) {
            await _attachmentsDao.applyRemoteLWWBatch(
              remoteAttachments.map(_fromAttachmentDto).toList(),
            );
          }

          if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
            return false;
          }

          // Posizionamento: il server restituisce lo stato autoritativo a ogni
          // sync. Se nel frattempo l'utente ha riordinato ancora, non si
          // sovrascrive la modifica in volo: resta sporca e parte al giro di
          // recupero.
          var orderingChanged = false;
          final remoteOrdering = response.ordering;
          if (remoteOrdering != null) {
            if (state.syncOrdering) {
              final currentOrdering = _encodeOrdering(await _exportOrdering());
              final remoteJson = _encodeOrdering(remoteOrdering.data);
              if (currentOrdering == orderingJson) {
                if (remoteJson != currentOrdering) {
                  orderingChanged = await _applyOrdering(remoteOrdering.data);
                  _orderingSnapshot = _encodeOrdering(await _exportOrdering());
                } else {
                  // Nessuna modifica remota: riusa il JSON già calcolato
                  // invece di rileggere le cartelle dal database.
                  _orderingSnapshot = currentOrdering;
                }
              } else {
                _orderingSnapshot = remoteJson;
              }
            }
            // La versione si aggiorna sempre: riattivando la sync, il push
            // locale parte sulla versione corrente del server.
            _orderingVersion = remoteOrdering.version;
            await _persistOrderingState();
          }

          if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
            return false;
          }

          if (response.fullResync) {
            // Cursore più vecchio della retention dei tombstone del server:
            // la risposta è lo stato completo. Le righe pulite che il server
            // non elenca sono state eliminate mentre eravamo offline.
            await _foldersDao.deleteCleanNotIn({
              for (final f in response.folders) f.id,
            });
            await _notesDao.deleteCleanNotIn({
              for (final n in response.notes) n.id,
            });
            if (remoteAttachments != null) {
              await _attachmentsDao.deleteCleanNotIn({
                for (final a in remoteAttachments) a.id,
              });
            }
          }

          // Tombstone locali ormai inutili (confermati dal server o ricevuti
          // da lui): eliminati fisicamente, non si accumulano nel DB locale.
          await _foldersDao.purgeCleanTombstones();
          await _notesDao.purgeCleanTombstones();
          if (serverSupportsAttachments || remoteAttachments != null) {
            await _attachmentsDao.purgeCleanTombstones();
          }

          await _syncMetaDao.setSyncCursor(response.serverTime);

          if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
            return false;
          }

          // Si rilegge dal DB SOLO se il DB locale è cambiato rispetto allo
          // stato in memoria: il server ha restituito righe, è stato un
          // full_resync oppure sono stati riparati dei record. Con "sync al
          // cambio nota" attiva ogni cambio nota avvia un giro: rileggere e
          // ricostruire l'intero archivio a ogni giro, anche con risposta
          // vuota, era puro lavoro sprecato. markSynced e la purge dei
          // tombstone non toccano nulla che la UI mostri.
          if (repaired || response.fullResync || orderingChanged) {
            await _ref.read(folderProvider.notifier).refreshFromDb();
            await _ref.read(notesProvider.notifier).refreshFromDb();
          } else {
            if (response.folders.isNotEmpty) {
              await _ref.read(folderProvider.notifier).refreshFromDb();
            }
            if (response.notes.isNotEmpty || conflictCopyIds.isNotEmpty) {
              // Anche gli id delle copie di conflitto: non sono nella
              // risposta, e senza includerli la copia resterebbe invisibile
              // (niente lista, niente avviso) fino a un refresh completo.
              await _ref.read(notesProvider.notifier).applyRemoteChanges([
                for (final n in response.notes) n.id,
                ...conflictCopyIds,
              ]);
            }
          }

          // Allegati: la lista si ricarica solo se il DB è cambiato.
          if ((remoteAttachments?.isNotEmpty ?? false) ||
              (remoteAttachments != null && response.fullResync) ||
              repaired) {
            _attachmentBridge?.notifyChanged();
          }

          final syncedAt = DateTime.now();
          final prefs = await SharedPreferences.getInstance();
          await prefs.setInt(
            _prefLastSyncTime,
            syncedAt.millisecondsSinceEpoch,
          );

          if (!_isCurrentSession(generation) ||
              serverUrl != state.serverUrl ||
              !mounted) {
            return false;
          }
          final wasQuotaExceeded = state.quotaExceeded;
          final storage = response.storage;
          final quotaExceeded = storage?.quotaExceeded ?? state.quotaExceeded;
          state = state.copyWith(
            isOnline: true,
            isSyncing: false,
            lastSyncTime: () => syncedAt,
            lastSyncMessage: () => null,
            lastSyncMessageKind: () => quotaExceeded
                ? SyncMessageKind.warning
                : SyncMessageKind.success,
            lastSyncMessageReason: () =>
                quotaExceeded ? SyncMessageReason.quota : null,
            lastError: () => null,
            quotaKnown: true,
            quotaUsageKnown: true,
            quotaTotalKnown: true,
            storageAvailableBytes: () => null,
            storageUsageBytes: storage?.usageBytes ?? state.storageUsageBytes,
            storageQuotaBytes: storage?.quotaBytes ?? state.storageQuotaBytes,
            quotaExceeded: quotaExceeded,
            quotaWarningTick: quotaExceeded && !wasQuotaExceeded
                ? state.quotaWarningTick + 1
                : state.quotaWarningTick,
          );
          if (quotaExceeded != wasQuotaExceeded) {
            await _persistQuotaExceeded(quotaExceeded);
          }
          return true;
        });
        if (!applied) return false;
        _rememberOnline(true);
        // Dopo ogni sync riuscita: upload in attesa e auto-download.
        if (mounted && serverSupportsAttachments) {
          unawaited(_ref.read(attachmentTransferServiceProvider).pump());
        }
        return true;
      }
      return false; // irraggiungibile: il ciclo ritorna o lancia
    } catch (e) {
      // Un errore (anche 401) della sessione precedente non deve toccare la
      // sessione nuova.
      if (!_isCurrentSession(generation)) return false;
      final isAuthError = e is SyncApiException && e.statusCode == 401;
      final isBlocked = _isAccountBlocked(e);
      final isRejected = e is SyncApiException && e.statusCode == 422;
      final isRateLimited = e is SyncApiException && e.statusCode == 429;
      final isQuotaExceeded =
          e is SyncApiException &&
          e.statusCode == 409 &&
          e.code == 'quota_exceeded';
      // 502 = risposta 200 non decodificabile: il server ha risposto, quindi
      // non è offline; il messaggio deve dire che il problema è la risposta.
      final isBadResponse = e is SyncApiException && e.statusCode == 502;
      // Blocchi di plausibilità locali (DATA-04/SEC-05/SEC-06): il messaggio
      // dell'eccezione porta già conteggi/motivo espliciti e va mostrato
      // com'è; il full_resync in attesa di conferma è un avviso, non un
      // errore, e non deve innescare retry automatici.
      final isFullResyncBlocked =
          e is SyncApiException &&
          e.code == 'full_resync_confirmation_required';
      final isServerTimeInvalid =
          e is SyncApiException &&
          (e.code == 'server_time_regression' ||
              e.code == 'server_time_future');
      if (isFullResyncBlocked || isServerTimeInvalid) {
        _resyncRequested = false;
      }
      // Un errore di SQLite locale non dice nulla sulla raggiungibilità del
      // server: prima veniva mostrato come "server non raggiungibile".
      final isLocalDbError = e is DatabaseException;
      final isServerBusy = e is SyncApiException && e.statusCode == 503;
      final isInvalidUrl =
          e is SyncApiException &&
          e.code == SyncApiException.invalidServerUrlCode;
      // Restrizione riattivata a metà giro: il rifiuto insecure del
      // client è il motivo dello switch, non URL invalido né
      // irraggiungibile; sessione conservata.
      final isHttpBlocked =
          e is SyncApiException &&
          e.code == SyncApiException.httpBlockedBySettingCode;
      final isLocalNetworkDenied = e is LocalNetworkPermissionDeniedException;
      if (isLocalDbError) {
        debugPrint('SyncNotifier: errore del database locale: $e');
      }
      // Qualunque risposta HTTP (401, 422, 429, 500, 502, 503...) prova che il
      // server è raggiungibile: l'indicatore resta Online. Offline solo per
      // timeout/trasporto. Un errore DB locale non cambia la raggiungibilità.
      final nextOnline = _serverRespondedTo(e)
          ? true
          : isLocalDbError
          ? state.isOnline
          : false;
      if (isQuotaExceeded) {
        final wasQuotaExceeded = state.quotaExceeded;
        state = state.copyWith(
          isOnline: true,
          isSyncing: false,
          quotaExceeded: true,
          quotaWarningTick: wasQuotaExceeded
              ? state.quotaWarningTick
              : state.quotaWarningTick + 1,
          lastError: () => null,
          lastSyncMessage: () => null,
          lastSyncMessageKind: () => SyncMessageKind.warning,
          lastSyncMessageReason: () => SyncMessageReason.quota,
        );
        if (!wasQuotaExceeded) await _persistQuotaExceeded(true);
        _rememberOnline(true);
        return false;
      }
      state = state.copyWith(
        isAuthenticated: isAuthError || isBlocked
            ? false
            : state.isAuthenticated,
        isOnline: nextOnline,
        isSyncing: false,
        lastError: () => isFullResyncBlocked || isServerTimeInvalid
            ? null
            : e is SyncApiException
            ? e.message
            : e.toString(),
        lastSyncMessage: () =>
            isFullResyncBlocked || isServerTimeInvalid ? e.message : null,
        lastSyncMessageKind: () => isFullResyncBlocked
            ? SyncMessageKind.warning
            : SyncMessageKind.error,
        lastSyncMessageReason: () => isFullResyncBlocked || isServerTimeInvalid
            ? null
            : isBlocked
            ? SyncMessageReason.accountBlocked
            : isAuthError
            ? SyncMessageReason.auth
            : isRateLimited
            ? SyncMessageReason.rateLimited
            : isRejected
            ? SyncMessageReason.rejected
            : isBadResponse
            ? SyncMessageReason.invalidResponse
            : isLocalNetworkDenied
            ? SyncMessageReason.localNetworkPermission
            : isHttpBlocked
            ? SyncMessageReason.httpBlockedBySetting
            : isInvalidUrl
            ? SyncMessageReason.invalidUrl
            : isLocalDbError
            ? SyncMessageReason.localError
            : isServerBusy
            ? SyncMessageReason.serverBusy
            : e is SyncApiException && e.statusCode != null
            ? SyncMessageReason.serverError
            : SyncMessageReason.unreachable,
      );
      _rememberOnline(nextOnline);
      if (isAuthError || isBlocked) {
        await _endSession(generation);
      }
      return false;
    }
  }

  /// Ripara i record rifiutati dal server (422) portandoli in uno stato
  /// valido: una nota con `folder_id` sconosciuto al server viene spostata
  /// fuori da ogni cartella, una cartella con `parent_id` sconosciuto diventa
  /// radice. Le righe riparate risultano modificate (`dirty`, `updated_at`
  /// nuovo) e verranno inviate al tentativo successivo. Nessun dato di
  /// contenuto va perso.
  ///
  /// Gli id non validi si riparano PRIMA dei riferimenti: se il server ha
  /// rifiutato sia una cartella sia una nota che la referenzia, rimappare
  /// l'id per primo evita di spostare inutilmente la nota alla radice.
  Future<void> _repairRejected(List<SyncRejectedItem> rejected) async {
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;

    for (final r in rejected.where((r) => r.reason == 'invalid_id')) {
      // L'id non è valido per il server (es. riga importata/corrotta da una
      // vecchia versione): il contenuto resta, cambia solo la chiave. Il
      // replaceId rimappa già figli e note di una cartella.
      if (r.kind == 'note') {
        await _notesDao.replaceId(r.id, _uuid.v4());
      } else if (r.kind == 'folder') {
        await _foldersDao.replaceId(r.id, _uuid.v4(), now);
      } else if (r.kind == 'attachment') {
        await _attachmentsDao.replaceId(r.id, _uuid.v4());
      }
    }

    for (final r in rejected.where((r) => r.reason != 'invalid_id')) {
      if (r.kind == 'note') {
        final row = await _notesDao.getById(r.id);
        if (row == null) continue;
        if (r.reason == 'invalid_updated_at' ||
            r.reason == 'invalid_created_at') {
          // Riga legacy/importata con timestamp non valido: il server non
          // la promuove più a "adesso", quindi la riparazione è locale.
          await _notesDao.upsert(
            row.copyWith(
              createdAt: row.createdAt <= 0 ? now : row.createdAt,
              updatedAt: now,
              deletedAt: (row.deletedAt != null && row.deletedAt! <= 0)
                  ? now
                  : row.deletedAt,
            ),
          );
          continue;
        }
        final folderId = row.folderId;
        if (folderId == null) continue;
        // Se la cartella esiste ancora (magari appena riparata in questa
        // stessa passata), il riferimento è valido: spostare la nota alla
        // radice perderebbe un'associazione che il retry può salvare.
        final folder = await _foldersDao.getById(folderId);
        if (folder == null || folder.deletedAt != null) {
          await _notesDao.upsert(row.copyWith(folderId: null, updatedAt: now));
        }
      } else if (r.kind == 'attachment') {
        await _repairRejectedAttachment(r, now);
      } else if (r.kind == 'folder') {
        final row = await _foldersDao.getById(r.id);
        if (row == null) continue;
        if (r.reason == 'invalid_updated_at') {
          await _foldersDao.upsert(
            row.copyWith(
              updatedAt: now,
              deletedAt: (row.deletedAt != null && row.deletedAt! <= 0)
                  ? now
                  : row.deletedAt,
            ),
          );
          continue;
        }
        final parentId = row.parentId;
        if (parentId == null) continue;
        final parent = await _foldersDao.getById(parentId);
        if (parent == null || parent.deletedAt != null) {
          await _foldersDao.upsert(
            row.copyWith(parentId: null, updatedAt: now),
          );
        }
      }
    }
  }

  /// Ripara un allegato rifiutato dal server (contratto §7.4):
  /// `blob_missing` ⇒ si ricarica il file se esiste ancora in locale, altrimenti
  /// la riga resta in errore visibile; `invalid_folder_id` ⇒ radice; altri
  /// motivi ⇒ rifiutato in modo permanente (non blocca più il batch).
  Future<void> _repairRejectedAttachment(SyncRejectedItem r, int now) async {
    final row = await _attachmentsDao.getById(r.id);
    if (row == null) return;
    switch (r.reason) {
      case 'invalid_updated_at':
      case 'invalid_created_at':
        // Come nota/cartella: timestamp legacy riparato localmente. Senza,
        // un tombstone con deleted_at invalido verrebbe ripushate a ogni
        // sync (i tombstone entrano sempre nel push) bloccando il batch.
        await _attachmentsDao.update(
          row.copyWith(
            createdAt: row.createdAt <= 0 ? now : row.createdAt,
            updatedAt: now,
            deletedAt: (row.deletedAt != null && row.deletedAt! <= 0)
                ? now
                : row.deletedAt,
          ),
        );
      case 'blob_missing':
        final hasFile = await _ref
            .read(attachmentStoreProvider)
            .exists(row.sha256);
        if (hasFile) {
          await _attachmentsDao.markUploadPending(row.id);
        } else {
          await _attachmentsDao.markRejected(row.id);
        }
      // Contratto §7.4: il server ha rifiutato la cartella, quindi la riga
      // passa alla radice a prescindere dallo stato locale (una cartella
      // attiva ma non accettata dal server creerebbe un ciclo di rifiuti).
      case 'invalid_folder_id':
        await _attachmentsDao.moveToRoot(row.id, now);
      default:
        await _attachmentsDao.markRejected(row.id);
    }
  }

  /// Downloads remote user preferences and applies them locally
  Future<void> fetchRemoteUserSettings() async {
    // Impostazioni aspetto fuori dalla v1 WebDAV (design §1).
    if (!state.isAuthenticated || state.isWebDav) return;
    final generation = _sessionGeneration;
    final serverUrl = state.serverUrl;
    // Mai interattivo: gate LAN negato = nessuna richiesta, in
    // silenzio (sync/check mostrano già il motivo dedicato).
    if (!_gateAllowed(
      await _localNetworkGate(interactive: false, url: serverUrl),
    )) {
      return;
    }
    if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
      return;
    }

    final mark = _reachabilityMark();
    final settingsRevision = _ref.read(settingsProvider.notifier).revision;
    try {
      final remoteSettings = await _authorizedRequest(
        expectedServerUrl: serverUrl,
        (token) => _withNetworkRetry(
          () => _apiService.getUserSettings(baseUrl: serverUrl, token: token),
        ),
      );
      if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
        return;
      }
      _networkSuccessCount++;
      unawaited(
        _ref
            .read(settingsProvider.notifier)
            .applyRemoteSettings(
              remoteSettings,
              expectedRevision: settingsRevision,
            ),
      );
    } catch (e) {
      // Se nel frattempo un'altra richiesta è riuscita (all'avvio gira in
      // parallelo alla sync), questo fallimento è vecchio: vedi
      // [_reachabilityMark].
      await _handleRequestError(e, generation, serverUrl, mark: mark);
    }
  }

  @override
  bool get isAuthenticated => state.isAuthenticated;

  /// Sends updated preferences to PUT /api/v1/user/settings.
  ///
  /// Esito tipizzato per il chiamante (SettingsNotifier): WebDAV =
  /// [SyncSettingsPushOutcome.unsupported] (scarto, niente retry
  /// infinito); gate LAN negato o nessuna sessione =
  /// [SyncSettingsPushOutcome.deferred] (pending senza timer, al
  /// prossimo trigger naturale); fallimento transitorio =
  /// [SyncSettingsPushOutcome.retryLater]. Mai interattivo.
  @override
  Future<SyncSettingsPushOutcome> pushUserSettings(
    UserSettingsDto settings,
  ) async {
    if (state.isWebDav) return SyncSettingsPushOutcome.unsupported;
    if (!state.isAuthenticated) return SyncSettingsPushOutcome.deferred;
    final generation = _sessionGeneration;
    final serverUrl = state.serverUrl;
    if (!_gateAllowed(
      await _localNetworkGate(interactive: false, url: serverUrl),
    )) {
      return SyncSettingsPushOutcome.deferred;
    }
    if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
      return SyncSettingsPushOutcome.unsupported;
    }

    try {
      await _authorizedRequest(
        expectedServerUrl: serverUrl,
        (token) => _withNetworkRetry(
          () => _apiService.updateUserSettings(
            baseUrl: serverUrl,
            token: token,
            settings: settings,
          ),
        ),
      );
      // Sessione cambiata durante la PUT: il payload apparteneva
      // alla precedente, non va ritentato sulla nuova.
      return _isCurrentSession(generation) && serverUrl == state.serverUrl
          ? SyncSettingsPushOutcome.sent
          : SyncSettingsPushOutcome.unsupported;
    } catch (e) {
      await _handleRequestError(e, generation, serverUrl);
      if (!_isCurrentSession(generation) || serverUrl != state.serverUrl) {
        return SyncSettingsPushOutcome.unsupported;
      }
      // URL invalido o restrizione riattivata a metà push: nessun
      // timer, payload pending finché l'utente non ricollega una
      // destinazione valida o disattiva la restrizione (trigger
      // naturale).
      if (e is SyncApiException &&
          (e.code == SyncApiException.invalidServerUrlCode ||
              e.code == SyncApiException.httpBlockedBySettingCode)) {
        return SyncSettingsPushOutcome.deferred;
      }
      return SyncSettingsPushOutcome.retryLater;
    }
  }
}

final StateNotifierProvider<SyncNotifier, SyncConfig> syncProvider =
    StateNotifierProvider<SyncNotifier, SyncConfig>((ref) {
      final apiService = ref.watch(syncApiServiceProvider);
      final secureStorage = ref.watch(secureStorageProvider);
      return SyncNotifier(ref, apiService, secureStorage);
    });
