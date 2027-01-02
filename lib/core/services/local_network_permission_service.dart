import 'dart:async';
import 'dart:io' show InternetAddress, InternetAddressType, Platform;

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

/// Risoluzione DNS di un hostname, iniettabile nei test così nessuna
/// suite dipende dalla rete reale. Il default è
/// `InternetAddress.lookup` con tipo `any` (IPv4 e IPv6 insieme: basta
/// un indirizzo locale tra i risultati perché la connessione possa
/// essere gated).
typedef LocalNetworkAddressResolver = Future<List<InternetAddress>> Function(
  String host,
);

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
/// Un hostname https arbitrario (`nas.casa`, split-DNS) non è
/// classificabile dalla sola stringa: se risolve verso un indirizzo
/// privato è gated allo stesso modo, quindi [ensureForUrl] lo risolve
/// via DNS — ma solo se il permesso non è già concesso, così il caso
/// comune (permesso concesso, o Android < 17) non paga nessuna
/// risoluzione. La risoluzione è solo un gate UX (prompt o messaggio
/// esplicito invece del timeout silenzioso), non un confine di
/// sicurezza: niente cache, niente pinning, e ogni suo fallimento è
/// fail-open, perché l'enforcement vero resta del sistema operativo e
/// un fail-closed romperebbe i server pubblici (Cloudflare incluso)
/// per un errore DNS transitorio. `http://nas.casa` resta rifiutato
/// da `cleanServerUrl`: la risoluzione non allarga http in chiaro.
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
    this._resolver,
    this._resolutionTimeout = const Duration(seconds: 3),
  });

  final MethodChannel _channel;
  final bool? _isAndroid;

  /// Timeout di sicurezza SOLO per il prompt interattivo: lungo
  /// (l'utente deve poter leggere e decidere), serve unicamente a
  /// non restare appesi per sempre se il lato nativo non risponde
  /// mai (activity distrutta col prompt aperto). Il controllo non
  /// interattivo è sincrono lato Kotlin e non ha timeout.
  final Duration _interactiveTimeout;

  /// Resolver DNS iniettato, o null per `InternetAddress.lookup`.
  final LocalNetworkAddressResolver? _resolver;

  /// Tetto alla risoluzione DNS: oltre, fail-open senza prompt
  /// tardivo — un gate UX non deve ritardare la sync di un server
  /// pubblico per un resolver lento.
  final Duration _resolutionTimeout;

  bool get _supported => _isAndroid ?? Platform.isAndroid;

  /// Controlla (e se [interactive] chiede) il permesso per raggiungere
  /// [url].
  ///
  /// URL già classificati locali ([isLocalNetworkServerUrl]) seguono il
  /// percorso storico: prompt se [interactive], solo controllo
  /// altrimenti. Hostname https non classificati
  /// ([localNetworkResolutionHost]) vengono risolti via DNS solo se il
  /// permesso risulta negato al controllo: concesso o canale in errore
  /// significa nessuna risoluzione. Se la risoluzione trova almeno un
  /// indirizzo locale, [interactive] chiede il permesso e
  /// l'automatico riporta il rifiuto; in ogni altro caso (risoluzione
  /// fallita, vuota, in timeout, solo indirizzi non locali) è
  /// [LocalNetworkPermissionResult.notNeeded].
  ///
  /// Un canale assente o in errore non blocca il tentativo: si procede
  /// come prima di questa correzione e l'eventuale timeout resta il
  /// messaggio generico. Solo un rifiuto esplicito dell'utente produce
  /// [LocalNetworkPermissionResult.denied]. Hostname e indirizzi
  /// risolti non vengono mai registrati in log.
  Future<LocalNetworkPermissionResult> ensureForUrl(
    String url, {
    required bool interactive,
  }) async {
    if (!_supported) return LocalNetworkPermissionResult.notNeeded;
    if (isLocalNetworkServerUrl(url)) {
      return _requestOrCheck(interactive: interactive);
    }
    final host = localNetworkResolutionHost(url);
    if (host == null) return LocalNetworkPermissionResult.notNeeded;
    // Controllo prima della risoluzione: permesso già concesso (o
    // Android < 17, dove il lato nativo lo riporta concesso) e canale
    // in errore chiudono qui, senza toccare il DNS.
    final check = await _invokePermission('checkPermission');
    if (check != _PermissionOutcome.denied) {
      return LocalNetworkPermissionResult.notNeeded;
    }
    if (!await _resolvesToLocalNetwork(host)) {
      return LocalNetworkPermissionResult.notNeeded;
    }
    // Risolve in LAN e permesso negato: l'automatico lo riporta senza
    // prompt, l'interattivo chiede come per un URL già locale.
    if (!interactive) return LocalNetworkPermissionResult.denied;
    return _requestOrCheck(interactive: true);
  }

  /// Prompt (o controllo) per un URL locale certo, con l'esito storico:
  /// concesso/negato, canale in errore o prompt mai risolto non
  /// bloccano il tentativo.
  Future<LocalNetworkPermissionResult> _requestOrCheck({
    required bool interactive,
  }) async {
    final outcome = await _invokePermission(
      interactive ? 'requestPermission' : 'checkPermission',
      timeout: interactive ? _interactiveTimeout : null,
    );
    return switch (outcome) {
      _PermissionOutcome.granted => LocalNetworkPermissionResult.granted,
      _PermissionOutcome.denied => LocalNetworkPermissionResult.denied,
      // Canale assente/in errore o prompt mai risolto: non blocca il
      // tentativo (il sistema operativo applica comunque la Local
      // Network Protection alla connessione vera).
      _PermissionOutcome.unavailable => LocalNetworkPermissionResult.notNeeded,
    };
  }

  /// True se [host] risolve verso almeno un indirizzo della rete
  /// locale fisica. Qualsiasi fallimento (errore del resolver, timeout,
  /// nessun risultato) è false: fail-open, nessun prompt tardivo se la
  /// risoluzione si sblocca dopo il timeout.
  Future<bool> _resolvesToLocalNetwork(String host) async {
    final List<InternetAddress> addresses;
    try {
      final resolver = _resolver ?? _lookup;
      addresses = await resolver(host).timeout(_resolutionTimeout);
    } catch (_) {
      return false;
    }
    return addresses.any(
      (address) => isLocalNetworkResolvedAddress(address.rawAddress),
    );
  }

  static Future<List<InternetAddress>> _lookup(String host) =>
      InternetAddress.lookup(host, type: InternetAddressType.any);

  /// Invoca [method] sul canale nativo traducendo assenza/errori del
  /// canale e timeout in [_PermissionOutcome.unavailable]. Solo un
  /// `true` esplicito è concesso: `false` e `null` sono rifiuto, come
  /// nel percorso storico.
  Future<_PermissionOutcome> _invokePermission(
    String method, {
    Duration? timeout,
  }) async {
    try {
      final pending = _channel.invokeMethod<bool>(method);
      final granted = timeout == null
          ? await pending
          : await pending.timeout(timeout);
      return granted == true
          ? _PermissionOutcome.granted
          : _PermissionOutcome.denied;
    } on MissingPluginException {
      return _PermissionOutcome.unavailable;
    } on PlatformException {
      return _PermissionOutcome.unavailable;
    } on TimeoutException {
      return _PermissionOutcome.unavailable;
    }
  }
}

/// Esito grezzo del canale nativo, prima della traduzione in
/// [LocalNetworkPermissionResult] (che dipende dal percorso).
enum _PermissionOutcome { granted, denied, unavailable }

/// Il permesso di rete locale è stato negato: distinto da un timeout di
/// rete, così la UI può spiegare cosa concedere invece di un generico
/// "tempo scaduto".
class LocalNetworkPermissionDeniedException implements Exception {
  const LocalNetworkPermissionDeniedException();

  @override
  String toString() => 'LocalNetworkPermissionDeniedException';
}
