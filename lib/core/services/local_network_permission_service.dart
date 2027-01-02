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

  /// Http fuori dall'allowlist locale con la restrizione attiva
  /// (default): nessuna risoluzione, nessuna richiesta, su ogni
  /// piattaforma. L'utente può disattivare la restrizione nelle
  /// impostazioni sync, con avvisi.
  httpBlockedBySetting,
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
/// Un hostname arbitrario (`nas.casa`, split-DNS) non è
/// classificabile dalla sola stringa: se risolve verso un indirizzo
/// privato è gated allo stesso modo, quindi [ensureForUrl] lo risolve
/// via DNS — ma solo se il permesso non è già concesso, così il caso
/// comune (permesso concesso, o Android < 17) non paga nessuna
/// risoluzione. La risoluzione è solo un gate UX (prompt o messaggio
/// esplicito invece del timeout silenzioso), non un confine di
/// sicurezza: niente pinning (solo coalescing in-flight e TTL breve
/// dell'esito non locale, vedi [_nonLocalCacheTtl]), e ogni suo
/// fallimento è
/// fail-open, perché l'enforcement vero resta del sistema operativo e
/// un fail-closed romperebbe i server pubblici (Cloudflare incluso)
/// per un errore DNS transitorio.
///
/// La restrizione http alla rete locale (default attiva) è l'unico
/// confine qui: http fuori dall'allowlist locale
/// ([isHttpOutsideLocalAllowlist]) con restrizione attiva è rifiutato
/// prima di DNS, canale nativo e rete, su ogni piattaforma. Con la
/// restrizione disattivata dall'utente (opt-in con avvisi rossi) non
/// c'è nessun controllo di privatezza: pubblico, misto, risoluzione
/// fallita/vuota/lenta procedono tutti, e la risoluzione di un nome
/// http serve solo al gate UX del permesso — prompt solo se il nome
/// risolve anche a un indirizzo locale fisico e il permesso è negato
/// (automatico: rifiuto riportato, mai prompt).
///
/// Il permesso si chiede solo su azione esplicita dell'utente (login,
/// collegamento WebDAV, sync manuale): i trigger automatici fanno solo
/// il controllo, mai un prompt a sorpresa mentre si scrive una nota.
/// Su ogni altra piattaforma, e su Android < 17 dove l'accesso locale è
/// implicito nel permesso INTERNET, è un no-op.
class LocalNetworkPermissionService {
  LocalNetworkPermissionService({
    this._channel = const MethodChannel('io.github.scripta/local_network'),
    this._isAndroid,
    this._interactiveTimeout = const Duration(seconds: 120),
    this._resolver,
    this._resolutionTimeout = const Duration(seconds: 3),
    this._nonLocalCacheTtl = const Duration(seconds: 30),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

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

  /// TTL breve della cache del solo esito NON locale: con permesso
  /// negato, trigger ripetuti verso lo stesso hostname pubblico non
  /// devono ri-risolvere DNS a ogni giro. L'esito locale non si
  /// cachea mai (prompt/rifiuto sempre da risoluzione fresca) e
  /// nemmeno errori/timeout (fail-open transitorio non si fissa).
  final Duration _nonLocalCacheTtl;
  final DateTime Function() _now;

  /// Risoluzioni in corso per host: richieste concorrenti verso lo
  /// stesso hostname condividono una sola risoluzione.
  final Map<String, Future<bool>> _inFlightResolutions = {};

  /// Host -> scadenza cache esito non locale.
  final Map<String, DateTime> _nonLocalUntil = {};

  bool get _supported => _isAndroid ?? Platform.isAndroid;

  /// Controlla (e se [interactive] chiede) il permesso per raggiungere
  /// [url].
  ///
  /// URL già classificati locali ([isLocalNetworkServerUrl]) seguono il
  /// percorso storico: prompt se [interactive], solo controllo
  /// altrimenti. Hostname non classificati
  /// ([localNetworkResolutionHost]: https sempre, http solo con la
  /// restrizione disattivata) vengono risolti via DNS solo se il
  /// permesso risulta negato al controllo: concesso o canale in errore
  /// significa nessuna risoluzione. Se la risoluzione trova almeno un
  /// indirizzo locale fisico (anche misto a pubblici), [interactive]
  /// chiede il permesso e l'automatico riporta il rifiuto; in ogni
  /// altro caso (risoluzione fallita, vuota, in timeout, solo
  /// indirizzi non locali) è
  /// [LocalNetworkPermissionResult.notNeeded] e si procede.
  ///
  /// Un canale assente o in errore non blocca il tentativo: si procede
  /// come prima di questa correzione e l'eventuale timeout resta il
  /// messaggio generico. Solo un rifiuto esplicito dell'utente produce
  /// [LocalNetworkPermissionResult.denied]. Hostname e indirizzi
  /// risolti non vengono mai registrati in log.
  ///
  /// Http fuori dall'allowlist locale con restrizione attiva
  /// ([restrictHttpToLocalNetwork], default) è gestito prima di tutto
  /// il resto e su ogni piattaforma:
  /// [LocalNetworkPermissionResult.httpBlockedBySetting] senza
  /// toccare DNS né canale nativo. Restrizione spenta: nessun
  /// controllo di privatezza, solo il percorso permesso qui sopra.
  Future<LocalNetworkPermissionResult> ensureForUrl(
    String url, {
    required bool interactive,
    bool restrictHttpToLocalNetwork = true,
  }) async {
    // Restrizione attiva e http fuori allowlist: rifiuto prima di
    // DNS, canale nativo e piattaforma. Mai prompt per una
    // destinazione che la restrizione vieta.
    if (restrictHttpToLocalNetwork && isHttpOutsideLocalAllowlist(url)) {
      return LocalNetworkPermissionResult.httpBlockedBySetting;
    }
    if (!_supported) return LocalNetworkPermissionResult.notNeeded;
    if (isLocalNetworkServerUrl(url)) {
      return _requestOrCheck(interactive: interactive);
    }
    final host = localNetworkResolutionHost(
      url,
      allowHttpOutsideLocalAllowlist: !restrictHttpToLocalNetwork,
    );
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
  Future<bool> _resolvesToLocalNetwork(String host) {
    final cachedUntil = _nonLocalUntil[host];
    if (cachedUntil != null) {
      if (_now().isBefore(cachedUntil)) return Future.value(false);
      _nonLocalUntil.remove(host);
    }
    final inFlight = _inFlightResolutions[host];
    if (inFlight != null) return inFlight;
    final resolution = () async {
      try {
        final addresses = await _resolve(host);
        if (addresses == null || addresses.isEmpty) return false;
        final isLocal = addresses.any(
          (address) => isLocalNetworkResolvedAddress(address.rawAddress),
        );
        if (!isLocal) {
          _nonLocalUntil[host] = _now().add(_nonLocalCacheTtl);
        }
        return isLocal;
      } finally {
        _inFlightResolutions.remove(host);
      }
    }();
    _inFlightResolutions[host] = resolution;
    return resolution;
  }

  /// Risoluzione con tetto temporale; null su errore/timeout. Sempre
  /// fail-open: è un gate UX del permesso, non un confine.
  Future<List<InternetAddress>?> _resolve(String host) async {
    try {
      final resolver = _resolver ?? _lookup;
      return await resolver(host).timeout(_resolutionTimeout);
    } catch (_) {
      return null;
    }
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

/// Http fuori dall'allowlist locale rifiutato dal gate con la
/// restrizione attiva: [result] è
/// [LocalNetworkPermissionResult.httpBlockedBySetting]. Distinto da
/// un errore di rete: la UI deve nominare lo switch, mai un generico
/// "server irraggiungibile". Nessun hostname nel messaggio.
class HttpBlockedBySettingException implements Exception {
  const HttpBlockedBySettingException(this.result);
  final LocalNetworkPermissionResult result;

  @override
  String toString() => 'HttpBlockedBySettingException(${result.name})';
}
