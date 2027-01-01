import '../webdav/webdav_errors.dart';

/// Severità del messaggio mostrato sotto l'ultima sync. Evita che la UI
/// interpreti il testo (o che un errore venga dipinto con l'icona verde del
/// successo).
enum SyncMessageKind { info, success, warning, error }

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

  /// Solo WebDAV connesso: l'URL DAV è HTTP su LAN/VPN. La UI mostra
  /// l'avviso credenziale-in-chiaro da questo flag, mai derivandolo da
  /// [serverUrl] (che sul WebDAV non contiene l'URL DAV).
  final bool webdavIsLanHttp;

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
  final bool quotaExceeded;

  /// Falso quando il trasporto non dichiara una quota (WebDAV senza
  /// RFC 4331): la UI non deve mostrare "0 B" né "illimitato". Sul backend
  /// la quota è sempre nota dopo l'autenticazione, quindi default vero.
  final bool quotaKnown;
  final int storageUsageBytes;
  final int storageQuotaBytes; // 0 = illimitato (solo se quotaKnown)
  final int quotaWarningTick;
  final DateTime? lastSyncTime;
  final String? lastSyncMessage;
  final SyncMessageKind? lastSyncMessageKind;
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
    this.webdavIsLanHttp = false,
    this.webdavErrorKind,
    this.webdavConnectError,
    this.isAuthenticated = false,
    this.isOnline = false,
    this.isSyncing = false,
    this.syncOrdering = true,
    this.quotaExceeded = false,
    this.quotaKnown = true,
    this.storageUsageBytes = 0,
    this.storageQuotaBytes = 0,
    this.quotaWarningTick = 0,
    this.lastSyncTime,
    this.lastSyncMessage,
    this.lastSyncMessageKind,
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
    bool? webdavIsLanHttp,
    WebDavErrorKind? Function()? webdavErrorKind,
    WebDavConnectError? Function()? webdavConnectError,
    bool? isAuthenticated,
    bool? isOnline,
    bool? isSyncing,
    bool? syncOrdering,
    bool? quotaExceeded,
    bool? quotaKnown,
    int? storageUsageBytes,
    int? storageQuotaBytes,
    int? quotaWarningTick,
    DateTime? Function()? lastSyncTime,
    String? Function()? lastSyncMessage,
    SyncMessageKind? Function()? lastSyncMessageKind,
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
      webdavIsLanHttp: webdavIsLanHttp ?? this.webdavIsLanHttp,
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
      quotaExceeded: quotaExceeded ?? this.quotaExceeded,
      quotaKnown: quotaKnown ?? this.quotaKnown,
      storageUsageBytes: storageUsageBytes ?? this.storageUsageBytes,
      storageQuotaBytes: storageQuotaBytes ?? this.storageQuotaBytes,
      quotaWarningTick: quotaWarningTick ?? this.quotaWarningTick,
      lastSyncTime: lastSyncTime != null ? lastSyncTime() : this.lastSyncTime,
      lastSyncMessage: lastSyncMessage != null
          ? lastSyncMessage()
          : this.lastSyncMessage,
      lastSyncMessageKind: lastSyncMessageKind != null
          ? lastSyncMessageKind()
          : this.lastSyncMessageKind,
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
        other.webdavIsLanHttp == webdavIsLanHttp &&
        other.webdavErrorKind == webdavErrorKind &&
        other.webdavConnectError == webdavConnectError &&
        other.isAuthenticated == isAuthenticated &&
        other.isOnline == isOnline &&
        other.isSyncing == isSyncing &&
        other.syncOrdering == syncOrdering &&
        other.quotaExceeded == quotaExceeded &&
        other.quotaKnown == quotaKnown &&
        other.storageUsageBytes == storageUsageBytes &&
        other.storageQuotaBytes == storageQuotaBytes &&
        other.quotaWarningTick == quotaWarningTick &&
        other.lastSyncTime == lastSyncTime &&
        other.lastSyncMessage == lastSyncMessage &&
        other.lastSyncMessageKind == lastSyncMessageKind &&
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
    webdavIsLanHttp,
    webdavErrorKind,
    webdavConnectError,
    isAuthenticated,
    isOnline,
    isSyncing,
    syncOrdering,
    quotaExceeded,
    quotaKnown,
    storageUsageBytes,
    storageQuotaBytes,
    quotaWarningTick,
    lastSyncTime,
    lastSyncMessage,
    lastSyncMessageKind,
    lastError,
  ]);
}
