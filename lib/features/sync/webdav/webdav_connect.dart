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
///   mappa su chiavi l10n `webdav_error_<kind>` e
///   `webdav_connect_error_<error>`. Nessun errore contiene
///   credenziali, URL o corpi di risposta del server.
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
    required this.isUnencryptedHttp,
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
    this.remoteNoteBytes = 0,
    this.remoteAttachmentCount = 0,
    this.remoteAttachmentBytes = 0,
  });

  /// Host da mostrare (identità = host + cartella), mai l'URL completo.
  final String host;

  /// Cartella dedicata effettiva sul server.
  final String folder;

  /// HTTP non cifrato (non loopback): in chiaro viaggia una
  /// credenziale riutilizzabile con accesso a tutti i file, non un
  /// token (§8). La UI chiede una conferma separata.
  final bool isUnencryptedHttp;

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

  /// Serve una conferma esplicita dell'anteprima prima del primo sync:
  /// dati su entrambi i lati, vault diverso, HTTP LAN, file sconosciuti,
  /// credenziali solo in memoria, manifest recuperato dal prev, o
  /// totale remoto sopra soglia (download massiccio al primo giro).
  /// Ogni avviso mostrato nel dialog è anche un motivo di conferma:
  /// nessun avviso aggirabile da un chiamante senza callback.
  bool get requiresConfirmation =>
      vaultMismatch ||
      isUnencryptedHttp ||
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

/// [allowHttpOutsideLocalAllowlist] è un callback riletto dal client a
/// ogni richiesta (come backend/blob): riattivare la restrizione a
/// metà giro/probe/trasferimento ferma le nuove richieste in chiaro
/// fuori allowlist.
WebDavClient makeWebDavClient({
  required String url,
  required String username,
  required String password,
  WebDavHttpClientFactory? httpClientFactory,
  bool Function()? allowHttpOutsideLocalAllowlist,
}) => WebDavClient(
  baseUrl: url,
  allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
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
  bool allowHttpOutsideLocalAllowlist = false,
}) {
  final cleaned = _clean(
    url,
    allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
  );
  final segments = Uri.parse(cleaned).pathSegments
      .where((s) => s.isNotEmpty)
      .toList();
  final isDavPath =
      _containsSequence(segments, const ['remote.php', 'dav', 'files']) ||
      _containsSequence(segments, const ['remote.php', 'webdav']);
  if (isDavPath) {
    return [
      discoverNextcloudWebDavUrl(
        cleaned,
        username,
        folder: folder,
        allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
      ),
    ];
  }
  if (!isValidWebDavFolderName(folder)) {
    throw const WebDavException(WebDavErrorKind.invalidConfig);
  }
  final candidates = <String>[
    discoverNextcloudWebDavUrl(
      cleaned,
      username,
      folder: folder,
      allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
    ),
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

String _clean(String url, {bool allowHttpOutsideLocalAllowlist = false}) {
  try {
    return cleanServerUrl(
      url,
      allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
    );
  } on ServerUrlException catch (e) {
    // Come in costruzione client: rifiuto solo per restrizione
    // attiva = motivo tipizzato dello switch, non invalidConfig.
    if (e.problem == ServerUrlProblem.insecure &&
        isValidHttpOutsideLocalAllowlistUrl(url)) {
      throw const WebDavConnectException(
        WebDavConnectError.httpBlockedBySetting,
      );
    }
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
  bool Function()? allowHttpOutsideLocalAllowlist,
}) async {
  // Candidati/forma: valore corrente; la rete del probe resta
  // guardata per-richiesta dal callback passato ai client.
  final allowNow = allowHttpOutsideLocalAllowlist?.call() ?? false;
  final candidates = webDavUrlCandidates(
    url,
    username,
    folder: folder,
    allowHttpOutsideLocalAllowlist: allowNow,
  );
  final exact = _clean(url, allowHttpOutsideLocalAllowlist: allowNow);
  final successes = <WebDavResolvedTarget>[];
  WebDavException? exactError;
  WebDavException? lastError;
  for (final candidate in candidates) {
    try {
      successes.add(
        await _probeCandidate(
          candidate,
          allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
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
  bool Function()? allowHttpOutsideLocalAllowlist,
}) async {
  final client = makeWebDavClient(
    url: candidate,
    allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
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
        allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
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
        allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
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
