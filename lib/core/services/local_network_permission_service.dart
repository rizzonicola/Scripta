import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

import '../utils/server_url.dart';

/// Esito del controllo del permesso di rete locale Android.
enum LocalNetworkPermissionResult {
  /// URL non locale, piattaforma senza il permesso, o Android < 17:
  /// nessuna azione necessaria.
  notNeeded,

  /// Permesso già concesso (o appena concesso dal prompt).
  granted,

  /// Permesso negato dall'utente: la connessione verso la LAN verrebbe
  /// lasciata in timeout dal sistema, meglio dirlo subito.
  denied,
}

/// Permesso runtime `ACCESS_LOCAL_NETWORK` (Android 17, targetSdk 37).
///
/// PERCHÉ esiste: con targetSdk 37 Android applica la Local Network
/// Protection — senza questo permesso ogni connessione TCP verso un
/// indirizzo della rete locale fisica (192.168/16, 10/8, `.local`, …)
/// resta appesa fino a timeout, senza errore esplicito, per qualunque
/// libreria di rete, dart:io incluso. È il sintomo visto sul campo:
/// stesso server raggiungibile via Cloudflare e via VPN NetBird
/// (100.64/10, interfaccia tunnel non gated), timeout in LAN.
///
/// Il permesso si chiede solo su azione esplicita dell'utente (login,
/// collegamento WebDAV, sync manuale): i trigger automatici fanno solo
/// il controllo, mai un prompt a sorpresa mentre si scrive una nota.
/// Su ogni altra piattaforma, e su Android < 17 dove l'accesso locale è
/// implicito nel permesso INTERNET, è un no-op.
class LocalNetworkPermissionService {
  const LocalNetworkPermissionService({
    this._channel = const MethodChannel('io.github.scripta/local_network'),
    this._isAndroid,
    this._interactiveTimeout = const Duration(seconds: 120),
  });

  final MethodChannel _channel;
  final bool? _isAndroid;

  /// Timeout di sicurezza SOLO per il prompt interattivo: lungo
  /// (l'utente deve poter leggere e decidere), serve unicamente a
  /// non restare appesi per sempre se il lato nativo non risponde
  /// mai (activity distrutta col prompt aperto). Il controllo non
  /// interattivo è sincrono lato Kotlin e non ha timeout.
  final Duration _interactiveTimeout;

  bool get _supported => _isAndroid ?? Platform.isAndroid;

  /// Controlla (e se [interactive] chiede) il permesso per raggiungere
  /// [url]. URL non locali non toccano mai il canale nativo.
  ///
  /// Un canale assente o in errore non blocca il tentativo: si procede
  /// come prima di questa correzione e l'eventuale timeout resta il
  /// messaggio generico. Solo un rifiuto esplicito dell'utente produce
  /// [LocalNetworkPermissionResult.denied].
  Future<LocalNetworkPermissionResult> ensureForUrl(
    String url, {
    required bool interactive,
  }) async {
    if (!_supported || !isLocalNetworkServerUrl(url)) {
      return LocalNetworkPermissionResult.notNeeded;
    }
    try {
      final pending = _channel.invokeMethod<bool>(
        interactive ? 'requestPermission' : 'checkPermission',
      );
      final granted = interactive
          ? await pending.timeout(_interactiveTimeout)
          : await pending;
      return granted == true
          ? LocalNetworkPermissionResult.granted
          : LocalNetworkPermissionResult.denied;
    } on MissingPluginException {
      return LocalNetworkPermissionResult.notNeeded;
    } on PlatformException {
      return LocalNetworkPermissionResult.notNeeded;
    } on TimeoutException {
      // Prompt mai risolto: come un canale in errore, non blocca il
      // tentativo (il sistema operativo applica comunque la Local
      // Network Protection alla connessione vera).
      return LocalNetworkPermissionResult.notNeeded;
    }
  }
}

/// Il permesso di rete locale è stato negato: distinto da un timeout di
/// rete, così la UI può spiegare cosa concedere invece di un generico
/// "tempo scaduto".
class LocalNetworkPermissionDeniedException implements Exception {
  const LocalNetworkPermissionDeniedException();

  @override
  String toString() => 'LocalNetworkPermissionDeniedException';
}
