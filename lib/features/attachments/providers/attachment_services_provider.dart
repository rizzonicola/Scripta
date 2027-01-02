import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/attachments_dao.dart';
import '../../sync/services/sync_api_service.dart';
import '../services/attachment_store.dart';
import '../services/attachment_transfer_service.dart';
import '../services/blob_api_service.dart';
import 'attachment_prefs_provider.dart';

/// Ponte fra la sync e il modulo allegati.
///
/// PERCHÉ esiste: `SyncNotifier` deve usare il trasferimento (pump dopo ogni
/// sync, reset al cambio account) e il trasferimento deve usare
/// `SyncNotifier` (token e rinnovo sessione). Un import reciproco fra i due
/// provider sarebbe circolare: la sync scrive qui i propri hook all'avvio, il
/// modulo allegati li legge in modo pigro. Non dipende da nessuno dei due.
class AttachmentSyncBridge {
  /// Richiesta autenticata (con rinnovo del token su 401): `SyncNotifier`.
  AuthorizedCall? authorized;

  /// Vero se c'è una sessione e il server annuncia `caps.attachments`.
  bool Function()? canTransfer;

  /// Vero se il trasferimento è bloccato SOLO perché le caps del
  /// server non sono ancora note (nessuna sync riuscita in questa
  /// sessione), con sessione attiva e fuori da transizione/
  /// auth-blocked: un'azione esplicita può chiedere il permesso LAN.
  bool Function()? transferBlockedOnlyByUnknownCaps;

  /// Gate permesso di rete locale per l'URL attivo: vero se il giro
  /// di trasferimento può partire. [interactive] vero solo su azione
  /// esplicita (download/retry dell'utente): è l'unico caso in cui
  /// il prompt Android può comparire.
  Future<bool> Function(bool interactive)? localNetworkGate;

  /// Opt-in http fuori dall'allowlist locale (restrizione
  /// disattivata): letto dal client blob a ogni richiesta. Default
  /// (hook assente): restrizione attiva. L'autorizzazione resta
  /// [localNetworkGate].
  bool Function()? allowHttpOutsideLocalAllowlist;

  /// Un upload è finito: serve una sync per pubblicare la riga.
  void Function()? onUploaded;

  /// Il server ha risposto `quota_exceeded` durante un trasferimento.
  void Function()? onQuotaExceeded;

  /// Trasporto attivo WebDAV: il transfer service usa i callback sotto
  /// invece delle rotte blob del backend (stessa coda, stesso store).
  bool Function()? isWebDavTransport;

  /// Upload streaming di un blob sulla cartella WebDAV. Lancia
  /// [WebDavTransferFailure] con la classificazione per la UI.
  Future<void> Function(
    AttachmentRow row,
    void Function(int done, int total) onProgress, {
    Future<void> Function()? beforeMove,
  })?
  webdavUpload;

  /// Download streaming di un blob dalla cartella WebDAV nello store,
  /// con verifica hash lato adattatore.
  Future<void> Function(
    AttachmentRow row,
    void Function(int done, int total) onProgress,
  )?
  webdavDownload;

  /// Incrementato quando la tabella `attachments` o lo store cambiano senza
  /// passare da `AttachmentsNotifier` (sync, cascata cartelle, download
  /// completati): `AttachmentsNotifier` si ricarica dal DB.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  bool _disposed = false;

  /// No-op dopo la dispose: una sync che termina a container già chiuso non
  /// deve toccare un `ValueNotifier` smaltito.
  void notifyChanged() {
    if (!_disposed) revision.value++;
  }

  void dispose() {
    _disposed = true;
    revision.dispose();
  }
}

final attachmentSyncBridgeProvider = Provider<AttachmentSyncBridge>((ref) {
  final bridge = AttachmentSyncBridge();
  ref.onDispose(bridge.dispose);
  return bridge;
});

final attachmentsDaoProvider = Provider<AttachmentsDao>(
  (ref) => AttachmentsDao(),
);

final attachmentStoreProvider = Provider<AttachmentStore>(
  (ref) => AttachmentStore.defaultRoot(),
);

final blobApiServiceProvider = Provider<BlobApiService>((ref) {
  final bridge = ref.read(attachmentSyncBridgeProvider);
  final service = BlobApiService(
    null,
    () => bridge.allowHttpOutsideLocalAllowlist?.call() ?? false,
  );
  ref.onDispose(service.close);
  return service;
});

final attachmentTransferServiceProvider = Provider<AttachmentTransferService>((
  ref,
) {
  final bridge = ref.read(attachmentSyncBridgeProvider);
  final service = AttachmentTransferService(
    dao: ref.read(attachmentsDaoProvider),
    store: ref.read(attachmentStoreProvider),
    api: ref.read(blobApiServiceProvider),
    authorized: <T>(request) {
      final call = bridge.authorized;
      if (call == null) {
        // Sync non ancora inizializzata: come una sessione assente.
        throw const SyncApiException(
          'Sessione non disponibile',
          401,
          [],
          'invalid_token',
        );
      }
      return call<T>(request);
    },
    canTransfer: () => bridge.canTransfer?.call() ?? false,
    transferBlockedOnlyByUnknownCaps: () =>
        bridge.transferBlockedOnlyByUnknownCaps?.call() ?? false,
    localNetworkGate: (interactive) async =>
        bridge.localNetworkGate?.call(interactive) ?? true,
    // Letta a ogni giro: un cambio di preferenza vale subito.
    autoDownloadPolicy: () => ref.read(attachmentPrefsProvider),
    onChanged: bridge.notifyChanged,
    onUploaded: () => bridge.onUploaded?.call(),
    onQuotaExceeded: () => bridge.onQuotaExceeded?.call(),
    isWebDavTransport: () => bridge.isWebDavTransport?.call() ?? false,
    webdavUpload: (row, onProgress, {beforeMove}) {
      final upload = bridge.webdavUpload;
      if (upload == null) {
        throw const WebDavTransferFailure(TransferError.network);
      }
      return upload(row, onProgress, beforeMove: beforeMove);
    },
    webdavDownload: (row, onProgress, {beforeMove}) {
      final download = bridge.webdavDownload;
      if (download == null) {
        throw const WebDavTransferFailure(TransferError.network);
      }
      return download(row, onProgress);
    },
  );
  ref.onDispose(service.dispose);
  return service;
});
