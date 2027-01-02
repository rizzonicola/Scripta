import 'package:http/http.dart' as http;

import '../../../core/utils/server_url.dart';
import 'webdav_client.dart';
import 'webdav_errors.dart';

export 'webdav_errors.dart' show WebDavConnectError, WebDavConnectException;
import 'webdav_manifest.dart';

/// API pubblica di collegamento WebDAV per la UI (design §9, §16).
///
/// Contratto con la UI:
/// - [WebDavConnectPreview] è ciò che l'anteprima mostra PRIMA di toccare
///   dati locali o remoti: host e cartella (mai l'URL DAV intero, che nel
///   path contiene lo username), conteggi, avvisi LAN HTTP / credenziali
///   solo-in-memoria, file sconosciuti, mismatch di vault e necessità di
///   wipe per cambio identità.
/// - Gli errori sono [WebDavException] tipizzati (kind stabile): la UI li
///   mappa su chiavi l10n `webdav_error_<kind>`; finché le chiavi non
///   esistono, [webDavErrorMessage] fornisce il testo di stato. Nessun
///   errore contiene credenziali, URL o corpi di risposta del server.
/// - La password app Nextcloud incollata a gruppi con spazi viene
///   normalizzata (pattern stretto del client); una password generica
///   con spazi e simboli resta intatta.
/// Sopra questo totale remoto (note+allegati attivi) l'anteprima
/// richiede conferma esplicita anche senza altri avvisi: il primo
/// sync scaricherebbe centinaia di MiB. Solo conferma, nessun tetto
/// aggregato al download.
const int kWebDavPreviewConfirmationBytesThreshold = 256 * 1024 * 1024;

/// Somma byte saturata: totali enormi/legacy non traboccano in
/// negativo (e restano sopra soglia conferma).
int saturatingByteSum(Iterable<int> values) {
  const max = 9223372036854775807;
  var total = 0;
  for (final value in values) {
    if (value <= 0) continue;
    if (total > max - value) return max;
    total += value;
  }
  return total;
}

class WebDavConnectPreview {
  const WebDavConnectPreview({
    required this.host,
    required this.folder,
    required this.isLanHttp,
    required this.memoryOnlyCredentials,
    required this.localNoteCount,
    required this.remoteNoteCount,
    required this.remoteHasUnknownFiles,
    required this.remoteEmpty,
    required this.vaultMismatch,
    required this.requiresAccountSwitchWipe,
    this.folderExists = true,
    this.manifestMissingWithFiles = false,
    this.manifestRecoveredFromPrev = false,
    this.quotaKnown = false,
    this.quotaUsedBytes,
    this.quotaAvailableBytes,
    this.preconditionsSupported,
    this.remoteNoteBytes = 0,
    this.remoteAttachmentCount = 0,
    this.remoteAttachmentBytes = 0,
  });

  /// Host da mostrare (identità = host + cartella), mai l'URL completo.
  final String host;

  /// Cartella dedicata effettiva sul server.
  final String folder;

  /// HTTP su rete privata: in chiaro viaggia una credenziale
  /// riutilizzabile con accesso a tutti i file, non un token (§8).
  /// La UI chiede una conferma separata.
  final bool isLanHttp;

  /// Le credenziali correnti (se già collegate con questa identità)
  /// vivono solo in memoria: alla chiusura andranno reinserite.
  final bool memoryOnlyCredentials;

  final int localNoteCount;

  /// Note attive nel manifest remoto (0 se cartella vuota/assente).
  final int remoteNoteCount;

  /// Byte totali delle note attive remote (somma saturata delle
  /// dimensioni dichiarate nel manifest).
  final int remoteNoteBytes;

  /// Allegati attivi nel manifest remoto e loro byte totali
  /// (somma saturata).
  final int remoteAttachmentCount;
  final int remoteAttachmentBytes;

  /// Totale byte remoti attivi (note+allegati), saturato.
  int get remoteTotalBytes =>
      saturatingByteSum([remoteNoteBytes, remoteAttachmentBytes]);

  /// File non Scripta nella cartella: consiglio cartella dedicata.
  /// Non vengono mai cancellati dalla sync (§6.12).
  final bool remoteHasUnknownFiles;

  /// Nessun manifest e nessun file: il primo sync carica la libreria.
  final bool remoteEmpty;

  /// Il manifest appartiene a un altro vault rispetto allo stato locale:
  /// stop con conferma esplicita di fusione, mai merge silenzioso (§5).
  final bool vaultMismatch;

  /// Identità diversa da quella della libreria locale: collegamento
  /// solo dopo conferma con conteggi e wipe (policy esistente).
  final bool requiresAccountSwitchWipe;

  final bool folderExists;

  /// Manifest assente ma file presenti: stop, scelta esplicita
  /// importa/ricostruisci mai automatica (§6.2). Il connect fallisce
  /// con [WebDavConnectError.manifestMissingWithFiles].
  final bool manifestMissingWithFiles;

  /// Manifest principale illeggibile/assente, usato il prev valido.
  final bool manifestRecoveredFromPrev;

  final bool quotaKnown;
  final int? quotaUsedBytes;
  final int? quotaAvailableBytes;

  /// Esito test reale precondizioni; null = non testato in anteprima
  /// (il test scrive un file di prova: avviene al connect, non qui).
  final bool? preconditionsSupported;

  /// Serve una conferma esplicita dell'anteprima prima del primo sync:
  /// dati su entrambi i lati, vault diverso, HTTP LAN, file sconosciuti,
  /// credenziali solo in memoria, manifest recuperato dal prev, o
  /// totale remoto sopra soglia (download massiccio al primo giro).
  /// Ogni avviso mostrato nel dialog è anche un motivo di conferma:
  /// nessun avviso aggirabile da un chiamante senza callback.
  bool get requiresConfirmation =>
      vaultMismatch ||
      isLanHttp ||
      remoteHasUnknownFiles ||
      memoryOnlyCredentials ||
      manifestRecoveredFromPrev ||
      remoteTotalBytes > kWebDavPreviewConfirmationBytesThreshold ||
      (localNoteCount > 0 && remoteNoteCount > 0);

  @override
  String toString() =>
      'WebDavConnectPreview(host: $host, folder: $folder, '
      'local: $localNoteCount, remote: $remoteNoteCount, '
      'empty: $remoteEmpty, unknown: $remoteHasUnknownFiles, '
      'vaultMismatch: $vaultMismatch, wipe: $requiresAccountSwitchWipe)';
}

/// Testo di stato per un errore WebDAV, senza credenziali né URL.
/// Chiavi l10n concordate con la UI: `webdav_error_<kind.name>` e
/// `webdav_connect_error_<error.name>`; questi testi italiani sono il
/// fallback finché la UI non mappa le chiavi.
String webDavErrorMessage(Object error) {
  if (error is WebDavConnectException) {
    return switch (error.error) {
      WebDavConnectError.manifestMissingWithFiles =>
        'Sincronizzazione sospesa: nella cartella ci sono file ma manca '
            'il manifest Scripta. Dati locali conservati.',
      WebDavConnectError.manifestUnreadable =>
        'Sincronizzazione sospesa: manifest remoto illeggibile. '
            'Dati locali conservati.',
      WebDavConnectError.vaultMismatch =>
        'Sincronizzazione sospesa: la cartella contiene una libreria '
            'diversa da quella di questo dispositivo.',
      WebDavConnectError.confirmationRequired =>
        'Collegamento annullato: conferma richiesta.',
      WebDavConnectError.accountSwitchConfirmationRequired =>
        'Sincronizzazione sospesa: l\'account salvato non corrisponde '
            'ai dati locali. Ricollega per confermare.',
      WebDavConnectError.localNetworkPermissionDenied =>
        'Accesso alla rete locale negato: consenti a Scripta di '
            'accedere ai dispositivi sulla rete locale per raggiungere '
            'un server WebDAV in LAN.',
      WebDavConnectError.localStateUnreadable =>
        'Sincronizzazione sospesa per proteggere i dati: lo stato di '
            'sincronizzazione locale è illeggibile o di una versione '
            'più recente. Nulla è stato adottato o cancellato in '
            'automatico.',
      WebDavConnectError.localStateInconsistent =>
        'Sincronizzazione sospesa per proteggere i dati: lo stato di '
            'sincronizzazione locale è incompleto. Nulla è stato '
            'adottato o cancellato in automatico.',
      WebDavConnectError.remoteStateRegressed =>
        'Sincronizzazione sospesa per proteggere i dati: la libreria '
            'nella cartella cloud sembra più vecchia o diversa da '
            'quella sincronizzata da questo dispositivo. Nulla è '
            'stato adottato o cancellato in automatico.',
    };
  }
  if (error is WebDavException) {
    return switch (error.kind) {
      WebDavErrorKind.authentication =>
        'Credenziali WebDAV rifiutate: controlla username e password app. '
            'Con la verifica in due passaggi serve una password app.',
      WebDavErrorKind.forbidden =>
        'Accesso WebDAV negato: permessi insufficienti o cartella in '
            'sola lettura.',
      WebDavErrorKind.notFound =>
        'Cartella WebDAV non trovata: controlla indirizzo e cartella.',
      WebDavErrorKind.notWebDav =>
        'Il server non sembra offrire WebDAV a questo indirizzo.',
      WebDavErrorKind.parentMissing =>
        'Percorso WebDAV incompleto: manca una cartella genitore.',
      WebDavErrorKind.preconditionFailed =>
        'Sincronizzazione non riuscita: la libreria remota è cambiata '
            'durante il giro, riprova.',
      WebDavErrorKind.locked =>
        'Sincronizzazione non riuscita: risorsa bloccata dal server, '
            'riprova tra poco.',
      WebDavErrorKind.tooLarge =>
        'Un file è troppo grande per il server WebDAV.',
      WebDavErrorKind.rateLimited =>
        'Sincronizzazione non riuscita: limite di richieste raggiunto, '
            'riprova tra poco.',
      WebDavErrorKind.quotaExceeded =>
        'Sincronizzazione sospesa: spazio di archiviazione esaurito '
            'nella cartella cloud.',
      WebDavErrorKind.redirect =>
        'L\'indirizzo WebDAV è cambiato (redirect): riconfigura il '
            'collegamento con il nuovo indirizzo.',
      WebDavErrorKind.serverError =>
        'Sincronizzazione non riuscita: server temporaneamente occupato.',
      WebDavErrorKind.httpError =>
        'Sincronizzazione non riuscita: errore del server WebDAV.',
      WebDavErrorKind.network =>
        'Sincronizzazione non riuscita: server non raggiungibile.',
      WebDavErrorKind.tls =>
        'Connessione sicura non riuscita: certificato del server non '
            'valido o non verificabile.',
      WebDavErrorKind.digestOnly =>
        'Il server offre solo autenticazione Digest, non supportata: '
            'serve Basic con password app.',
      WebDavErrorKind.localError =>
        'Sincronizzazione non riuscita: errore locale durante il '
            'trasferimento di un file.',
      WebDavErrorKind.timeout =>
        'Sincronizzazione non riuscita: tempo scaduto durante la '
            'connessione al server.',
      WebDavErrorKind.invalidResponse =>
        'Sincronizzazione non riuscita: risposta del server non valida.',
      WebDavErrorKind.unsupportedFormat =>
        'La libreria remota usa un formato più recente: aggiorna '
            'Scripta per sincronizzarla.',
      WebDavErrorKind.checksumMismatch =>
        'Sincronizzazione sospesa: dati remoti corrotti o incompleti. '
            'Dati locali conservati.',
      WebDavErrorKind.validation =>
        'Sincronizzazione sospesa: dati remoti non validi. '
            'Dati locali conservati.',
      WebDavErrorKind.invalidConfig =>
        'Configurazione WebDAV non valida: controlla indirizzo, '
            'username e cartella.',
    };
  }
  return 'Sincronizzazione non riuscita: errore interno.';
}

/// Esito della risoluzione indirizzo: URL DAV completo canonicalizzato
/// (da salvare nel bundle), cartella effettiva e ciò che l'anteprima ha
/// visto. L'URL completo non va mai mostrato in UI né loggato.
class WebDavResolvedTarget {
  const WebDavResolvedTarget({
    required this.url,
    required this.folder,
    required this.folderExists,
    required this.manifest,
    required this.manifestEtag,
    required this.manifestRawBytes,
    required this.manifestRecoveredFromPrev,
    required this.manifestMissingWithFiles,
    required this.remoteHasUnknownFiles,
    required this.remoteEmpty,
    required this.quotaUsedBytes,
    required this.quotaAvailableBytes,
    required this.capabilities,
  });

  final String url;
  final String folder;
  final bool folderExists;
  final WebDavManifest? manifest;
  final String? manifestEtag;
  final List<int>? manifestRawBytes;
  final bool manifestRecoveredFromPrev;
  final bool manifestMissingWithFiles;
  final bool remoteHasUnknownFiles;
  final bool remoteEmpty;
  final int? quotaUsedBytes;
  final int? quotaAvailableBytes;
  final WebDavCapabilities capabilities;

  bool get quotaKnown => quotaUsedBytes != null || quotaAvailableBytes != null;
}

typedef WebDavHttpClientFactory = http.Client Function();

WebDavClient makeWebDavClient({
  required String url,
  required String username,
  required String password,
  WebDavHttpClientFactory? httpClientFactory,
}) => WebDavClient(
  baseUrl: url,
  username: username,
  password: password,
  httpClient: httpClientFactory?.call(),
  normalizeAppPassword: true,
);

/// Candidati URL in ordine di prova (§9): percorso Nextcloud/ownCloud
/// scoperto, URL + cartella (WebDAV generico), URL com'è (cartella
/// precisa). Se l'URL è già un percorso DAV Nextcloud, solo quello.
List<String> webDavUrlCandidates(
  String url,
  String username, {
  String folder = 'Scripta',
}) {
  final cleaned = _clean(url);
  final segments = Uri.parse(cleaned).pathSegments
      .where((s) => s.isNotEmpty)
      .toList();
  final isDavPath =
      _containsSequence(segments, const ['remote.php', 'dav', 'files']) ||
      _containsSequence(segments, const ['remote.php', 'webdav']);
  if (isDavPath) {
    return [discoverNextcloudWebDavUrl(cleaned, username, folder: folder)];
  }
  if (!isValidWebDavFolderName(folder)) {
    throw const WebDavException(WebDavErrorKind.invalidConfig);
  }
  final candidates = <String>[
    discoverNextcloudWebDavUrl(cleaned, username, folder: folder),
    // URL già terminante con la cartella dedicata: non annidarla
    // (…/Scripta/Scripta) come candidato generico.
    if (_lastSegment(cleaned) != folder) _appendSegment(cleaned, folder),
    cleaned,
  ];
  return candidates.toSet().toList();
}

bool _containsSequence(List<String> haystack, List<String> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var match = true;
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) match = false;
    }
    if (match) return true;
  }
  return false;
}

String _clean(String url) {
  try {
    return cleanServerUrl(url);
  } on ServerUrlException {
    throw const WebDavException(WebDavErrorKind.invalidConfig);
  }
}

String _appendSegment(String url, String segment) =>
    '$url/${Uri.encodeComponent(segment)}';

String? _parentUrl(String url) {
  final uri = Uri.parse(url);
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) return null;
  final parent = segments.sublist(0, segments.length - 1);
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  final port = uri.hasPort ? ':${uri.port}' : '';
  final path = parent.map(Uri.encodeComponent).join('/');
  return '${uri.scheme}://$host$port${path.isEmpty ? '' : '/$path'}';
}

String _lastSegment(String url) {
  final segments = Uri.parse(url).pathSegments
      .where((s) => s.isNotEmpty)
      .toList();
  return segments.isEmpty ? '' : segments.last;
}

/// Cartella effettiva di un URL candidato/risolto: ultimo segmento del
/// path, o l'host per una radice DAV senza segmenti (la cartella nel
/// bundle è identità/display, il percorso è già nell'URL). Usata sia
/// dalla risoluzione sia dal controllo pre-probe dello stato locale
/// per identità candidata: devono derivare la stessa identità.
String webDavFolderForCandidateUrl(String url) {
  final last = _lastSegment(url);
  return last.isEmpty ? Uri.parse(url).host : last;
}

/// Risolve l'indirizzo che l'utente conosce nel percorso DAV effettivo,
/// in sola lettura: PROPFIND/OPTIONS/GET manifest, nessuna scrittura.
/// Un candidato è valido se la cartella esiste, oppure manca ma il
/// genitore esiste (verrà creata al connect). 401/403 fermano subito
/// (credenziali/permessi: provare altri percorsi non aiuta e alimenta
/// il contatore anti brute-force); 404/non-WebDAV passano al candidato
/// successivo.
///
/// Un errore fatale su un candidato SUCCESSIVO (es. la radice esatta
/// risponde 401/redirect mentre il percorso Nextcloud scoperto è già
/// valido) non scarta il successo già ottenuto. Decisione fail-closed,
/// unica eccezione: un manifest esistente ma non supportato/illeggibile
/// su un altro candidato ferma tutto — lì c'è una libreria Scripta
/// vera, e collegarsi in silenzio a un'altra cartella creerebbe due
/// librerie divergenti.
Future<WebDavResolvedTarget> resolveWebDavTarget({
  required String url,
  required String username,
  required String password,
  String folder = 'Scripta',
  WebDavHttpClientFactory? httpClientFactory,
}) async {
  final candidates = webDavUrlCandidates(url, username, folder: folder);
  final exact = _clean(url);
  final successes = <WebDavResolvedTarget>[];
  WebDavException? exactError;
  WebDavException? lastError;
  for (final candidate in candidates) {
    try {
      successes.add(
        await _probeCandidate(
          candidate,
          username: username,
          password: password,
          httpClientFactory: httpClientFactory,
        ),
      );
    } on WebDavConnectException {
      // Manifest presente ma illeggibile su questo candidato: libreria
      // esistente, fail-closed anche con un successo precedente.
      rethrow;
    } on WebDavException catch (e) {
      final fatal =
          e.kind == WebDavErrorKind.authentication ||
          e.kind == WebDavErrorKind.forbidden ||
          e.kind == WebDavErrorKind.redirect ||
          e.kind == WebDavErrorKind.tls ||
          e.kind == WebDavErrorKind.digestOnly ||
          e.kind == WebDavErrorKind.unsupportedFormat;
      if (fatal && successes.isEmpty) rethrow;
      if (e.kind == WebDavErrorKind.unsupportedFormat) {
        // Manifest di formato futuro: libreria esistente, fail-closed.
        rethrow;
      }
      // Successo valido già in mano: l'errore fatale di questo
      // candidato (tipicamente la radice) non lo scarta; si continua
      // a cercare un candidato migliore (le credenziali sono già
      // state accettate, non è un tentativo a vuoto).
      lastError = e;
      if (candidate == exact) exactError = e;
    }
  }
  if (successes.isEmpty) {
    throw exactError ??
        lastError ??
        const WebDavException(WebDavErrorKind.notWebDav);
  }
  // Fail-closed: l'URL esatto dato dall'utente contiene file Scripta
  // senza manifest (libreria da recuperare a mano) e un altro
  // candidato è valido: collegarsi in silenzio all'altro creerebbe
  // due librerie divergenti. Come per il manifest illeggibile, stop.
  if (successes.length > 1 &&
      successes.any((t) => t.url == exact && t.manifestMissingWithFiles)) {
    throw const WebDavConnectException(
      WebDavConnectError.manifestMissingWithFiles,
    );
  }
  // Preferenza: una libreria Scripta esistente (manifest, o file senza
  // manifest da segnalare) vince su una cartella vuota/da creare, e
  // l'URL esatto dato dall'utente (root candidate: cartella precisa)
  // vince sul percorso scoperto. Senza librerie esistenti vale
  // l'ordine storico: Nextcloud scoperto, URL+cartella, URL com'è.
  int score(WebDavResolvedTarget t) =>
      (t.manifest != null ? 4 : 0) +
      (t.manifestMissingWithFiles ? 2 : 0) +
      (!t.remoteEmpty ? 1 : 0);
  final withLibrary = successes.where((t) => score(t) >= 2).toList();
  if (withLibrary.isNotEmpty) {
    withLibrary.sort((a, b) {
      final byScore = score(b).compareTo(score(a));
      if (byScore != 0) return byScore;
      final aExact = a.url == exact ? 0 : 1;
      final bExact = b.url == exact ? 0 : 1;
      return aExact.compareTo(bExact);
    });
    return withLibrary.first;
  }
  return successes.first;
}

Future<WebDavResolvedTarget> _probeCandidate(
  String candidate, {
  required String username,
  required String password,
  WebDavHttpClientFactory? httpClientFactory,
}) async {
  final client = makeWebDavClient(
    url: candidate,
    username: username,
    password: password,
    httpClientFactory: httpClientFactory,
  );
  try {
    List<WebDavEntry> rootEntries;
    var folderExists = true;
    try {
      rootEntries = await client.propfind(const [], depth: 1);
    } on WebDavException catch (e) {
      if (!e.isNotFound) rethrow;
      // Cartella assente: valida solo se il genitore esiste (altrimenti
      // questo candidato è un percorso inventato su un altro server).
      final parent = _parentUrl(candidate);
      if (parent == null) rethrow;
      final parentClient = makeWebDavClient(
        url: parent,
        username: username,
        password: password,
        httpClientFactory: httpClientFactory,
      );
      try {
        final parentEntries = await parentClient.propfind(const [], depth: 0);
        if (parentEntries.isEmpty || !parentEntries.first.isCollection) {
          rethrow;
        }
      } finally {
        parentClient.close();
      }
      folderExists = false;
      rootEntries = const [];
    }
    final self = rootEntries.where((e) => e.segments.isEmpty).firstOrNull;
    if (folderExists && self != null && !self.isCollection) {
      throw const WebDavException(WebDavErrorKind.notWebDav);
    }

    // Capacità: OPTIONS sulla cartella (o sul genitore se da creare).
    final WebDavCapabilities capabilities;
    if (folderExists) {
      capabilities = await client.options();
    } else {
      final parentClient = makeWebDavClient(
        url: _parentUrl(candidate)!,
        username: username,
        password: password,
        httpClientFactory: httpClientFactory,
      );
      try {
        capabilities = await parentClient.options();
      } finally {
        parentClient.close();
      }
    }

    var quotaUsed = capabilities.quotaUsedBytes;
    var quotaAvailable = capabilities.quotaAvailableBytes;
    if (folderExists) {
      try {
        final quota = await client.quota();
        quotaUsed = quota.usedBytes ?? quotaUsed;
        quotaAvailable = quota.availableBytes ?? quotaAvailable;
      } on WebDavException catch (e) {
        if (e.kind == WebDavErrorKind.authentication ||
            e.kind == WebDavErrorKind.forbidden) {
          rethrow;
        }
        // Quota non esposta: si procede senza (mai inventarla).
      }
    }

    // Manifest + prev fallback (§5/§6.2).
    WebDavManifest? manifest;
    String? manifestEtag;
    List<int>? manifestRaw;
    var recoveredFromPrev = false;
    var manifestUnreadable = false;
    if (folderExists) {
      try {
        final got = await client.getManifest();
        manifest = got.manifest;
        manifestEtag = got.etag;
        manifestRaw = got.rawBytes;
      } on WebDavException catch (e) {
        // Solo assenza/contenuto illeggibile: auth/rete/timeout/TLS
        // non vanno mascherati da manifest illeggibile o assente.
        if (!e.isNotFound && !_isManifestDecodeError(e.kind)) rethrow;
        if (!e.isNotFound) manifestUnreadable = true;
      }
      if (manifest == null) {
        try {
          final prev = await client.getManifest(
            segments: WebDavClient.manifestPrevSegments,
          );
          if (prev.manifest != null) {
            manifest = prev.manifest;
            manifestEtag = prev.etag;
            manifestRaw = prev.rawBytes;
            recoveredFromPrev = true;
            manifestUnreadable = false;
          }
        } on WebDavException catch (e) {
          // Solo assenza/contenuto illeggibile: auth/rete/timeout/TLS
          // non vanno mascherati da manifest illeggibile o assente.
          if (!e.isNotFound && !_isManifestDecodeError(e.kind)) rethrow;
          if (!e.isNotFound) manifestUnreadable = true;
        }
      }
    }

    // File presenti / sconosciuti.
    const knownRoot = {
      'manifest.json',
      'manifest.prev.json',
      'notes',
      'attachments',
    };
    var unknown = false;
    var hasScriptaFiles = false;
    for (final entry in rootEntries) {
      if (entry.segments.isEmpty) continue;
      if (!knownRoot.contains(entry.name)) unknown = true;
    }
    if (folderExists) {
      for (final sub in const ['notes', 'attachments']) {
        try {
          final entries = await client.propfind([sub], depth: 1);
          for (final entry in entries) {
            if (entry.segments.length < 2) continue;
            hasScriptaFiles = true;
            if (!_isKnownDataFile(sub, entry.name)) unknown = true;
          }
        } on WebDavException catch (e) {
          if (!e.isNotFound) rethrow;
        }
      }
    }
    final manifestMissingWithFiles =
        manifest == null && (hasScriptaFiles || manifestUnreadable);
    if (manifestUnreadable && manifest == null && !hasScriptaFiles) {
      // Manifest presente ma illeggibile e prev assente/invalido: stop.
      throw const WebDavConnectException(WebDavConnectError.manifestUnreadable);
    }
    final remoteEmpty = manifest == null && !hasScriptaFiles && !unknown;
    return WebDavResolvedTarget(
      url: candidate,
      folder: webDavFolderForCandidateUrl(candidate),
      folderExists: folderExists,
      manifest: manifest,
      manifestEtag: manifestEtag,
      manifestRawBytes: manifestRaw,
      manifestRecoveredFromPrev: recoveredFromPrev,
      manifestMissingWithFiles: manifestMissingWithFiles,
      remoteHasUnknownFiles: unknown,
      remoteEmpty: remoteEmpty,
      quotaUsedBytes: quotaUsed,
      quotaAvailableBytes: quotaAvailable,
      capabilities: capabilities,
    );
  } finally {
    client.close();
  }
}

/// Errori di contenuto del manifest: gli unici, con l'assenza, che il
/// fallback prev in anteprima può assorbire.
bool _isManifestDecodeError(WebDavErrorKind kind) =>
    kind == WebDavErrorKind.invalidResponse ||
    kind == WebDavErrorKind.checksumMismatch ||
    kind == WebDavErrorKind.validation;

bool _isKnownDataFile(String sub, String name) {
  if (name.contains('.scripta-tmp-')) return true;
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return false;
  final id = name.substring(0, dot);
  final ext = name.substring(dot + 1);
  if (!isValidWebDavId(id)) return false;
  return sub == 'notes'
      ? ext == 'md'
      : const {'pdf', 'jpg', 'png', 'webp', 'gif'}.contains(ext);
}
