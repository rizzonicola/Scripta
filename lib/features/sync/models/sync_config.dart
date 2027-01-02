import '../webdav/webdav_errors.dart';

/// Severità del messaggio mostrato sotto l'ultima sync. Evita che la UI
/// interpreti il testo (o che un errore venga dipinto con l'icona verde del
/// successo).
enum SyncMessageKind { info, success, warning, error }

/// Motivo tipizzato dell'ultimo messaggio di sync: la UI lo localizza
/// senza inferirlo da altri flag (quota, autenticazione, storage) e
/// senza duplicare riquadri dedicati. I primi sei sono gli avvisi
/// condivisi dai due trasporti; gli altri coprono gli errori backend
/// che prima viaggiavano come testo italiano grezzo.
enum SyncMessageReason {
  cancelled,
  pending,
  memoryOnly,
  quota,
  auth,
  fullResyncKept,
  accountBlocked,
  rateLimited,
  rejected,
  invalidResponse,
  localError,
  serverBusy,
  serverError,
  unreachable,
  internalError,

  /// Permesso Android di rete locale negato: il server è in LAN ma
  /// l'OS blocca la connessione finché l'utente non lo concede.
  /// Distinto da [unreachable] (rete/server giù): la UI deve dire
  /// cosa concedere, non "controlla la connessione".
  localNetworkPermission,

  /// URL del server non valido o non consentito (es. http pubblico):
  /// errore di configurazione locale, mai una risposta del server.
  /// Il dettaglio specifico (schema/componenti/http) resta in
  /// [SyncConfig.lastError].
  invalidUrl,

  /// Rimozione credenziali WebDAV fallita in disconnessione: la
  /// connessione (se attiva) resta tale, l'utente deve riprovare.
  disconnectFailed,

  /// Http fuori dall'allowlist locale con la restrizione attiva:
  /// sync fermata senza rete, sessione conservata. La UI nomina lo
  /// switch.
  httpBlockedBySetting,
}

/// Trasporto di sync attivo: uno solo alla volta. `backend` è il server
/// Scripta dedicato (comportamento storico, default), `webdav` è una
/// cartella WebDAV dell'utente (Nextcloud/ownCloud/…). Cambiare trasporto
/// passa sempre da disconnessione + nuova connessione, con le guardie
/// anti-mescolamento identità.
enum SyncTransport { backend, webdav }

class SyncConfig {
  final bool syncOnAppLaunch;
  final bool syncOnAppLifecycle;
  final bool syncOnNoteSwitch;
  final bool syncOnInactivity;
  final int inactivitySeconds; // minimum 10, default 30
  final SyncTransport transport;
  final String serverUrl;
  final String? username;

  /// Solo WebDAV: nome della cartella dedicata, per la riga identità
  /// `host · cartella`. Null sul backend.
  final String? webdavFolder;

  /// Solo WebDAV: host da mostrare in UI (mai l'URL DAV intero, che nel
  /// path contiene lo username). Null sul backend, dove si mostra
  /// [serverUrl].
  final String? webdavHost;

  /// Solo WebDAV connesso: l'URL DAV è HTTP non cifrato (non
  /// loopback: LAN/VPN o, a restrizione spenta, anche pubblico). La
  /// UI mostra
  /// l'avviso credenziale-in-chiaro da questo flag, mai derivandolo da
  /// [serverUrl] (che sul WebDAV non contiene l'URL DAV).
  final bool webdavIsUnencryptedHttp;

  /// Ultimo errore WebDAV tipizzato: la UI lo localizza
  /// (`webdav_error_<kind>`), nessun testo italiano duplicato in
  /// [lastError]/[lastSyncMessage] per questi errori.
  final WebDavErrorKind? webdavErrorKind;

  /// Ultimo errore di collegamento/recupero WebDAV tipizzato
  /// (`webdav_connect_error_<error>` in UI).
  final WebDavConnectError? webdavConnectError;
  final bool isAuthenticated;
  final bool isOnline;
  final bool isSyncing;
  final bool syncOrdering;

  /// Restrizione http in chiaro alla rete locale, default attiva:
  /// http solo verso loopback/allowlist locale. Spenta solo dopo
  /// avvisi rossi e conferma esplicita, ammette http anche fuori
  /// dall'allowlist, pubblico incluso, senza controllo di privatezza.
  /// Preferenza del dispositivo: azionabile anche da disconnessi,
  /// sopravvive a disconnect/riavvio.
  final bool restrictHttpToLocalNetwork;
  final bool quotaExceeded;

  /// Falso quando il trasporto non dichiara una quota (WebDAV senza
  /// RFC 4331): la UI non deve mostrare "0 B" né "illimitato". Sul backend
  /// la quota è sempre nota dopo l'autenticazione, quindi default vero.
  final bool quotaKnown;
  final int storageUsageBytes;
  final int storageQuotaBytes; // 0 = illimitato (solo se quotaKnown)

  /// Quota parziale (WebDAV RFC 4331): uso e totale sono noti solo se
  /// il server li dichiara entrambi. Senza questi flag, un solo valore
  /// noto verrebbe mostrato come 0/totale o uso/uso (falso pieno).
  /// Sul backend uso e totale arrivano insieme: default veri.
  final bool quotaUsageKnown;
  final bool quotaTotalKnown;

  /// Spazio disponibile dichiarato, se noto (quota parziale: può
  /// esserci questo senza uso, o viceversa). Null = non dichiarato.
  final int? storageAvailableBytes;
  final int quotaWarningTick;
  final DateTime? lastSyncTime;
  final String? lastSyncMessage;
  final SyncMessageKind? lastSyncMessageKind;

  /// Motivo tipizzato di [lastSyncMessageKind] (vedi [SyncMessageReason]).
  final SyncMessageReason? lastSyncMessageReason;
  final String? lastError;

  const SyncConfig({
    this.syncOnAppLaunch = true,
    this.syncOnAppLifecycle = true,
    this.syncOnNoteSwitch = true,
    this.syncOnInactivity = false,
    this.inactivitySeconds = 30,
    this.transport = SyncTransport.backend,
    this.serverUrl = '',
    this.username,
    this.webdavFolder,
    this.webdavHost,
    this.webdavIsUnencryptedHttp = false,
    this.webdavErrorKind,
    this.webdavConnectError,
    this.isAuthenticated = false,
    this.isOnline = false,
    this.isSyncing = false,
    this.syncOrdering = true,
    this.restrictHttpToLocalNetwork = true,
    this.quotaExceeded = false,
    this.quotaKnown = true,
    this.storageUsageBytes = 0,
    this.storageQuotaBytes = 0,
    this.quotaUsageKnown = true,
    this.quotaTotalKnown = true,
    this.storageAvailableBytes,
    this.quotaWarningTick = 0,
    this.lastSyncTime,
    this.lastSyncMessage,
    this.lastSyncMessageKind,
    this.lastSyncMessageReason,
    this.lastError,
  });

  bool get isWebDav => transport == SyncTransport.webdav;

  /// Connesso a un trasporto (qualsiasi). [isAuthenticated] resta il nome
  /// storico del campo: sul WebDAV significa "credenziali collegate", non
  /// una sessione con token.
  bool get isConnected => isAuthenticated;

  SyncConfig copyWith({
    bool? syncOnAppLaunch,
    bool? syncOnAppLifecycle,
    bool? syncOnNoteSwitch,
    bool? syncOnInactivity,
    int? inactivitySeconds,
    SyncTransport? transport,
    String? serverUrl,
    String? Function()? username,
    String? Function()? webdavFolder,
    String? Function()? webdavHost,
    bool? webdavIsUnencryptedHttp,
    WebDavErrorKind? Function()? webdavErrorKind,
    WebDavConnectError? Function()? webdavConnectError,
    bool? isAuthenticated,
    bool? isOnline,
    bool? isSyncing,
    bool? syncOrdering,
    bool? restrictHttpToLocalNetwork,
    bool? quotaExceeded,
    bool? quotaKnown,
    int? storageUsageBytes,
    int? storageQuotaBytes,
    bool? quotaUsageKnown,
    bool? quotaTotalKnown,
    int? Function()? storageAvailableBytes,
    int? quotaWarningTick,
    DateTime? Function()? lastSyncTime,
    String? Function()? lastSyncMessage,
    SyncMessageKind? Function()? lastSyncMessageKind,
    SyncMessageReason? Function()? lastSyncMessageReason,
    String? Function()? lastError,
  }) {
    return SyncConfig(
      syncOnAppLaunch: syncOnAppLaunch ?? this.syncOnAppLaunch,
      syncOnAppLifecycle: syncOnAppLifecycle ?? this.syncOnAppLifecycle,
      syncOnNoteSwitch: syncOnNoteSwitch ?? this.syncOnNoteSwitch,
      syncOnInactivity: syncOnInactivity ?? this.syncOnInactivity,
      inactivitySeconds: inactivitySeconds ?? this.inactivitySeconds,
      transport: transport ?? this.transport,
      serverUrl: serverUrl ?? this.serverUrl,
      username: username != null ? username() : this.username,
      webdavFolder: webdavFolder != null ? webdavFolder() : this.webdavFolder,
      webdavHost: webdavHost != null ? webdavHost() : this.webdavHost,
      webdavIsUnencryptedHttp:
          webdavIsUnencryptedHttp ?? this.webdavIsUnencryptedHttp,
      webdavErrorKind: webdavErrorKind != null
          ? webdavErrorKind()
          : this.webdavErrorKind,
      webdavConnectError: webdavConnectError != null
          ? webdavConnectError()
          : this.webdavConnectError,
      isAuthenticated: isAuthenticated ?? this.isAuthenticated,
      isOnline: isOnline ?? this.isOnline,
      isSyncing: isSyncing ?? this.isSyncing,
      syncOrdering: syncOrdering ?? this.syncOrdering,
      restrictHttpToLocalNetwork:
          restrictHttpToLocalNetwork ?? this.restrictHttpToLocalNetwork,
      quotaExceeded: quotaExceeded ?? this.quotaExceeded,
      quotaKnown: quotaKnown ?? this.quotaKnown,
      storageUsageBytes: storageUsageBytes ?? this.storageUsageBytes,
      storageQuotaBytes: storageQuotaBytes ?? this.storageQuotaBytes,
      quotaUsageKnown: quotaUsageKnown ?? this.quotaUsageKnown,
      quotaTotalKnown: quotaTotalKnown ?? this.quotaTotalKnown,
      storageAvailableBytes: storageAvailableBytes != null
          ? storageAvailableBytes()
          : this.storageAvailableBytes,
      quotaWarningTick: quotaWarningTick ?? this.quotaWarningTick,
      lastSyncTime: lastSyncTime != null ? lastSyncTime() : this.lastSyncTime,
      lastSyncMessage: lastSyncMessage != null
          ? lastSyncMessage()
          : this.lastSyncMessage,
      lastSyncMessageKind: lastSyncMessageKind != null
          ? lastSyncMessageKind()
          : this.lastSyncMessageKind,
      lastSyncMessageReason: lastSyncMessageReason != null
          ? lastSyncMessageReason()
          : this.lastSyncMessageReason,
      lastError: lastError != null ? lastError() : this.lastError,
    );
  }

  // Uguaglianza per valore: senza questa, `StateNotifier` (che confronta
  // `_state == value` prima di notificare i listener) tratta OGNI
  // `copyWith` come "cambiato" anche quando produce valori identici a
  // quelli già presenti — rilevante soprattutto per il poll periodico di
  // connettività (ogni 25s), che altrimenti farebbe ricostruire tutti i
  // widget che osservano `syncProvider` anche quando `isOnline` non cambia
  // davvero.
  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is SyncConfig &&
        other.syncOnAppLaunch == syncOnAppLaunch &&
        other.syncOnAppLifecycle == syncOnAppLifecycle &&
        other.syncOnNoteSwitch == syncOnNoteSwitch &&
        other.syncOnInactivity == syncOnInactivity &&
        other.inactivitySeconds == inactivitySeconds &&
        other.transport == transport &&
        other.serverUrl == serverUrl &&
        other.username == username &&
        other.webdavFolder == webdavFolder &&
        other.webdavHost == webdavHost &&
        other.webdavIsUnencryptedHttp == webdavIsUnencryptedHttp &&
        other.webdavErrorKind == webdavErrorKind &&
        other.webdavConnectError == webdavConnectError &&
        other.isAuthenticated == isAuthenticated &&
        other.isOnline == isOnline &&
        other.isSyncing == isSyncing &&
        other.syncOrdering == syncOrdering &&
        other.restrictHttpToLocalNetwork == restrictHttpToLocalNetwork &&
        other.quotaExceeded == quotaExceeded &&
        other.quotaKnown == quotaKnown &&
        other.storageUsageBytes == storageUsageBytes &&
        other.storageQuotaBytes == storageQuotaBytes &&
        other.quotaUsageKnown == quotaUsageKnown &&
        other.quotaTotalKnown == quotaTotalKnown &&
        other.storageAvailableBytes == storageAvailableBytes &&
        other.quotaWarningTick == quotaWarningTick &&
        other.lastSyncTime == lastSyncTime &&
        other.lastSyncMessage == lastSyncMessage &&
        other.lastSyncMessageKind == lastSyncMessageKind &&
        other.lastSyncMessageReason == lastSyncMessageReason &&
        other.lastError == lastError;
  }

  @override
  int get hashCode => Object.hashAll([
    syncOnAppLaunch,
    syncOnAppLifecycle,
    syncOnNoteSwitch,
    syncOnInactivity,
    inactivitySeconds,
    transport,
    serverUrl,
    username,
    webdavFolder,
    webdavHost,
    webdavIsUnencryptedHttp,
    webdavErrorKind,
    webdavConnectError,
    isAuthenticated,
    isOnline,
    isSyncing,
    syncOrdering,
    restrictHttpToLocalNetwork,
    quotaExceeded,
    quotaKnown,
    storageUsageBytes,
    storageQuotaBytes,
    quotaUsageKnown,
    quotaTotalKnown,
    storageAvailableBytes,
    quotaWarningTick,
    lastSyncTime,
    lastSyncMessage,
    lastSyncMessageKind,
    lastSyncMessageReason,
    lastError,
  ]);
}
