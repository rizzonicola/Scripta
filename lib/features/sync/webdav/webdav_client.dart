import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';
import 'package:xml/xml_events.dart';

import '../../../core/utils/http_guard.dart';
import '../../../core/utils/server_url.dart';
import 'webdav_errors.dart';
import 'webdav_etag.dart';
import 'webdav_manifest.dart';

export 'webdav_etag.dart' show normalizeETag, sameETag, strongETagOrNull;

/// Client WebDAV minimo e hardened (design §3, §8, §10).
///
/// Invarianti, non opzioni:
/// - redirect mai seguiti ([guardedSend] + controllo esplicito sullo
///   streaming): un 3xx è [WebDavErrorKind.redirect], nessuna seconda
///   richiesta con credenziali parte mai;
/// - Basic preemptive solo su HTTPS o HTTP già validato da
///   [cleanServerUrl] (fuori allowlist locale solo con l'opt-in
///   esplicito, riletto a ogni richiesta);
/// - URL costruiti solo da segmenti validati e confinati sotto la base;
///   `Destination` del MOVE same-origin per costruzione;
/// - upload streaming con `Content-Length` obbligatorio, mai chunked;
/// - tetti corpo espliciti per manifest/207/download;
/// - ETag debole = niente `If-Match` (mai inviato, §10);
/// - ETag sempre in forma canonica (webdav_etag.dart): getetag
///   PROPFIND anche senza virgolette e header `ETag` virgolettato
///   devono coincidere, mai confronti su stringhe grezze;
/// - errori senza credenziali né URL completi.
const int kWebDavPropfindMaxBytes = 16 * 1024 * 1024;
const int kWebDavMaxEntries = 50000;

/// Sopra questa soglia il corpo 207 passa da un pre-scan a eventi
/// (package:xml/xml_events) prima del DOM: un corpo piccolo resta sul
/// percorso DOM invariato, uno grande ostile viene abortito sui tetti
/// strutturali senza costruire l'albero.
const int kWebDavXmlPreScanThresholdBytes = 512 * 1024;
const int kWebDavXmlMaxStartElements = 700000;
const int kWebDavXmlMaxDepth = 64;
const int kWebDavXmlMaxAttributesPerElement = 64;
const int kWebDavXmlMaxAttributesTotal = 100000;
const int kWebDavXmlMaxTextNodeLength = 64 * 1024;

/// Tetto ingestione `getcontenttype`: oltre o con controlli = null,
/// mai troncato.
const int kWebDavContentTypeMaxLength = 256;

/// Tetto ingestione quota RFC 4331 (4 EiB): oltre = null (sconosciuta),
/// così le somme uso+disponibile non traboccano mai in negativo.
const int kWebDavQuotaMaxBytes = 1 << 62;
const Duration kWebDavDefaultTimeout = Duration(seconds: 30);

final RegExp _appPasswordGroupsPattern = RegExp(
  r'^[A-Za-z0-9]{4,}( [A-Za-z0-9]{4,})+$',
);
final RegExp _urlInMessagePattern = RegExp(r'[a-z][a-z0-9+.-]*://\S+');
final RegExp _singleQuotedPattern = RegExp(r"'[^']*'");
final RegExp _doubleQuotedPattern = RegExp(r'"[^"]*"');
final RegExp _slashTokenPattern = RegExp(r'\S*/\S*');
final RegExp _tlsWordPattern = RegExp(
  r'(?<![a-z0-9._-])'
  r'(?:handshake|certificate|tls(?:v?\d+(?:\.\d+)?)?|ssl\d*)'
  r'(?![a-z0-9.-])',
);
final RegExp _propstatOkPattern = RegExp(r'^HTTP/\d\.\d 200( |$)');
final RegExp _httpDatePattern = RegExp(
  r'^[A-Z][a-z]{2}, (\d{2}) ([A-Z][a-z]{2}) (\d{4}) '
  r'(\d{2}):(\d{2}):(\d{2}) GMT$',
);

/// Normalizza una app password incollata con spazi di raggruppamento
/// (Nextcloud le mostra a gruppi: `abcd efgh ijkl …`, §9). Solo se
/// l'intera stringa è gruppi alfanumerici separati da singoli spazi:
/// una password generica con spazi e simboli resta intatta.
String normalizeWebDavAppPassword(String raw) {
  final trimmed = raw.trim();
  if (_appPasswordGroupsPattern.hasMatch(trimmed)) {
    return trimmed.replaceAll(' ', '');
  }
  return trimmed;
}

/// Valida un nome cartella singolo (default `Scripta`, §4/§9):
/// max 100 caratteri e max 255 byte UTF-8 (limite componente
/// filesystem/server: 100 caratteri multibyte possono superarlo).
/// Stessa regola duplicata in core (`StoredWebDavCredentials`).
bool isValidWebDavFolderName(String name) =>
    name.isNotEmpty &&
    name.length <= 100 &&
    utf8.encode(name).length <= 255 &&
    name != '.' &&
    name != '..' &&
    name.trim() == name &&
    !name.endsWith('.') &&
    !name.contains('/') &&
    !name.contains(r'\') &&
    name.runes.every(
      (r) =>
          r >= 0x20 &&
          r != 0x7f &&
          !(r >= 0x202a && r <= 0x202e) &&
          !(r >= 0x2066 && r <= 0x2069) &&
          r != 0x200e &&
          r != 0x200f &&
          r != 0xfeff,
    );

/// Username con caratteri mai ammessi: `:` (separatore Basic auth
/// RFC 7617: uno username con colon renderebbe le credenziali
/// ambigue sul filo), controlli, bidi/invisibili (spoofing visivo
/// dell'identità mostrata/confrontata). Le altre regole (slash,
/// `.`/`..`) restano ai singoli call site come prima.
bool hasForbiddenWebDavUsernameRunes(String username) =>
    username.contains(':') ||
    username.runes.any(
      (r) =>
          r < 0x20 ||
          r == 0x7f ||
          (r >= 0x202a && r <= 0x202e) ||
          (r >= 0x2066 && r <= 0x2069) ||
          (r >= 0x200b && r <= 0x200f) ||
          r == 0x2060 ||
          r == 0xfeff,
    );

/// Discovery percorso Nextcloud/ownCloud da URL base (funzione pura, §9):
/// `https://cloud.example.com` + user + `Scripta` ->
/// `https://cloud.example.com/remote.php/dav/files/<user>/Scripta`.
/// Se l'URL è già un percorso DAV `…/remote.php/dav/files/<user>` aggiunge
/// solo la cartella; se include già una cartella sotto l'utente lo usa
/// com'è (cartella precisa rispettata). Username percent-encoded.
String discoverNextcloudWebDavUrl(
  String baseUrl,
  String username, {
  String folder = 'Scripta',
  bool allowHttpOutsideLocalAllowlist = false,
}) {
  final cleaned = _cleanOrThrow(
    baseUrl,
    allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
  );
  final user = username.trim();
  if (user.isEmpty ||
      user == '.' ||
      user == '..' ||
      user.contains('/') ||
      user.contains(r'\') ||
      hasForbiddenWebDavUsernameRunes(user)) {
    throw const WebDavException(WebDavErrorKind.invalidConfig);
  }
  if (!isValidWebDavFolderName(folder)) {
    throw const WebDavException(WebDavErrorKind.invalidConfig);
  }
  final uri = Uri.parse(cleaned);
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  final davIndex = _indexOfSequence(segments, const [
    'remote.php',
    'dav',
    'files',
  ]);
  final List<String> result;
  if (davIndex >= 0) {
    final afterUser = davIndex + 4; // remote.php/dav/files/<user>
    if (segments.length < afterUser) {
      result = [...segments, user, folder];
    } else {
      if (segments[davIndex + 3] != user) {
        throw const WebDavException(WebDavErrorKind.invalidConfig);
      }
      result = segments.length == afterUser
          ? [...segments, folder]
          : segments; // cartella già precisa: rispettata
    }
  } else if (_indexOfSequence(segments, const ['remote.php', 'webdav'])
      case final legacyIndex when legacyIndex >= 0) {
    // ownCloud legacy: /remote.php/webdav/ è la radice dell'utente.
    result = segments.length == legacyIndex + 2
        ? [...segments, folder]
        : segments;
  } else {
    result = [...segments, 'remote.php', 'dav', 'files', user, folder];
  }
  return _buildUri(uri, result).toString();
}

int _indexOfSequence(List<String> haystack, List<String> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var match = true;
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) match = false;
    }
    if (match) return i;
  }
  return -1;
}

/// Costruisce l'URI codificando ogni segmento con [Uri.encodeComponent]:
/// `Uri(pathSegments:)` lascerebbe `@` e altri sub-delim non codificati,
/// mentre lo username nel path va percent-encoded (§8).
Uri _buildUri(Uri base, List<String> segments, {bool collection = false}) {
  final host = base.host.contains(':') ? '[${base.host}]' : base.host;
  final port = base.hasPort ? ':${base.port}' : '';
  final path = segments.map(Uri.encodeComponent).join('/');
  return Uri.parse('${base.scheme}://$host$port/$path${collection ? '/' : ''}');
}

String _cleanOrThrow(
  String url, {
  bool allowHttpOutsideLocalAllowlist = false,
}) {
  try {
    return cleanServerUrl(
      url,
      allowHttpOutsideLocalAllowlist: allowHttpOutsideLocalAllowlist,
    );
  } on ServerUrlException catch (e) {
    // Rifiuto solo per restrizione attiva (forma valida fuori
    // allowlist, es. riattivata tra gate e costruzione del client):
    // errore tipizzato dello switch, fatale per chi lo riceve — la
    // risoluzione candidati non deve assorbirlo come candidato
    // fallito e completare con un successo precedente. Ambiguo o
    // invalido resta invalidConfig anche a restrizione spenta.
    if (e.problem == ServerUrlProblem.insecure &&
        isValidHttpOutsideLocalAllowlistUrl(url)) {
      throw const WebDavConnectException(
        WebDavConnectError.httpBlockedBySetting,
      );
    }
    throw const WebDavException(WebDavErrorKind.invalidConfig);
  }
}

class WebDavEntry {
  const WebDavEntry({
    required this.segments,
    required this.isCollection,
    this.etag,
    this.size,
    this.lastModified,
    this.contentType,
    this.quotaUsedBytes,
    this.quotaAvailableBytes,
  });

  /// Segmenti decodificati relativi alla base (vuoto = la base stessa).
  final List<String> segments;
  final bool isCollection;
  final String? etag;
  final int? size;
  final DateTime? lastModified;
  final String? contentType;

  /// Quota RFC 4331, se il server la espone.
  final int? quotaUsedBytes;
  final int? quotaAvailableBytes;

  String get name => segments.isEmpty ? '' : segments.last;
  bool get hasStrongETag => strongETagOrNull(etag) != null;
}

class WebDavCapabilities {
  const WebDavCapabilities({
    required this.davClasses,
    required this.allowedMethods,
    this.quotaUsedBytes,
    this.quotaAvailableBytes,
    this.preconditionsSupported,
  });

  final Set<String> davClasses;
  final Set<String> allowedMethods;
  final int? quotaUsedBytes;
  final int? quotaAvailableBytes;

  /// Esito del test reale di precondizione (§10); null = non testato.
  final bool? preconditionsSupported;

  bool get supportsPropfind =>
      allowedMethods.isEmpty || allowedMethods.contains('PROPFIND');
  bool get supportsMove =>
      allowedMethods.isEmpty || allowedMethods.contains('MOVE');
}

class WebDavBytesDownload {
  const WebDavBytesDownload({
    required this.bytes,
    required this.etag,
    required this.notModified,
  });

  final Uint8List bytes;
  final String? etag;

  /// 304 a un `If-None-Match`: bytes vuoti, niente da scaricare (§3).
  final bool notModified;
}

class WebDavStreamDownload {
  const WebDavStreamDownload({
    required this.stream,
    required this.etag,
    required this.contentLength,
    required this.notModified,
  });

  /// Stream già guardato (tetto, idle e scadenza totale).
  final Stream<List<int>> stream;
  final String? etag;
  final int? contentLength;
  final bool notModified;
}

class WebDavClient {
  /// [normalizeAppPassword]: true solo per provider Nextcloud/ownCloud
  /// (app password incollate a gruppi con spazi, §9). Default false:
  /// una password generica WebDAV con spazi resta intatta.
  WebDavClient({
    required String baseUrl,
    required String username,
    required String password,
    http.Client? httpClient,
    this.timeout = kWebDavDefaultTimeout,
    bool normalizeAppPassword = false,
    bool Function()? allowHttpOutsideLocalAllowlist,
  }) : _base = Uri.parse(
         _cleanOrThrow(
           baseUrl,
           allowHttpOutsideLocalAllowlist:
               allowHttpOutsideLocalAllowlist?.call() ?? false,
         ),
       ),
       _allowHttpOutsideLocalAllowlist =
           allowHttpOutsideLocalAllowlist ?? (() => false),
       _username = username.trim(),
       _password = normalizeAppPassword
           ? normalizeWebDavAppPassword(password)
           : password.trim(),
       _client = httpClient ?? http.Client(),
       _ownsClient = httpClient == null {
    if (_username.isEmpty ||
        hasForbiddenWebDavUsernameRunes(_username) ||
        _password.isEmpty ||
        _password.runes.any((r) => r < 0x20 || r == 0x7f)) {
      throw const WebDavException(WebDavErrorKind.invalidConfig);
    }
  }

  final Uri _base;

  /// Opt-in http fuori dall'allowlist locale, riletto a ogni
  /// richiesta dallo stato corrente (default: restrizione attiva),
  /// come backend e blob: riattivare la restrizione a metà
  /// giro/trasferimento ferma le NUOVE richieste in chiaro con
  /// errore tipizzato, senza dover ricostruire il client.
  /// L'autorizzazione di rete resta il gate unico del provider prima
  /// di ogni giro; un client costruito con la restrizione attiva
  /// rifiuta la base fuori allowlist già in costruzione. Una
  /// richiesta già in volo non viene interrotta: il controllo è
  /// prima di ogni invio.
  final bool Function() _allowHttpOutsideLocalAllowlist;

  /// La base è http fuori dall'allowlist locale (perimetro
  /// dell'opt-in): calcolato una volta, la base non cambia mai.
  late final bool _isHttpOutsideLocalAllowlist = isHttpOutsideLocalAllowlist(
    _base.toString(),
  );
  final String _username;
  final String _password;
  final http.Client _client;
  final bool _ownsClient;
  final Duration timeout;
  final Random _random = Random.secure();

  /// Segmenti della base, calcolati una volta: prima erano
  /// ri-derivati a ogni richiesta e a ogni href di un PROPFIND
  /// (fino a decine di migliaia di entry per listing).
  late final List<String> _baseSegments = _base.pathSegments
      .where((s) => s.isNotEmpty)
      .toList();

  /// Host per la UI (identità = host + cartella, §9): mai l'URL completo
  /// nei log; questo è solo per mostrarlo all'utente che l'ha configurato.
  String get host => _base.host;

  /// Chiave interna per lock/dedupe trasferimenti (mai loggata: il path
  /// contiene lo username). Senza password.
  String get identityKey => '$_base|$_username';
  bool get isHttps => _base.scheme == 'https';

  /// Classificazione per l'avviso non cifrato, non autorizzazione:
  /// una base http fuori allowlist esiste solo se ammessa in
  /// costruzione, e l'avviso resta anche a restrizione riattivata
  /// (come nella card).
  bool get isUnencryptedHttp => isUnencryptedHttpServerUrl(
    _base.toString(),
    allowHttpOutsideLocalAllowlist: true,
  );

  void close() {
    if (_ownsClient) _client.close();
  }

  // --- URL -----------------------------------------------------------------

  Uri _uriFor(List<String> segments, {bool collection = false}) {
    for (final segment in segments) {
      if (segment.isEmpty ||
          segment == '.' ||
          segment == '..' ||
          segment.length > 255 ||
          segment.contains('/') ||
          segment.contains(r'\') ||
          segment.runes.any((r) => r < 0x20 || r == 0x7f)) {
        throw const WebDavException(WebDavErrorKind.invalidConfig);
      }
    }
    return _buildUri(_base, [
      ..._baseSegments,
      ...segments,
    ], collection: collection);
  }

  Map<String, String> _headers([Map<String, String>? extra]) => {
    'authorization':
        'Basic ${base64Encode(utf8.encode('$_username:$_password'))}',
    ...?extra,
  };

  // --- Trasporto -----------------------------------------------------------

  /// Riverifica per-richiesta dell'opt-in: se l'utente ha
  /// riattivato la restrizione dopo la costruzione, nessuna nuova
  /// richiesta in chiaro fuori allowlist parte (nemmeno cleanup temp
  /// o MOVE di un trasferimento già iniziato) e l'errore è quello
  /// tipizzato del gate, così card e motivo restano quelli dello
  /// switch.
  void _requireHttpOutsideStillAllowed() {
    if (_isHttpOutsideLocalAllowlist && !_allowHttpOutsideLocalAllowlist()) {
      throw const WebDavConnectException(
        WebDavConnectError.httpBlockedBySetting,
      );
    }
  }

  Future<http.Response> _send(
    String method,
    List<String> segments, {
    bool collection = false,
    Map<String, String>? headers,
    List<int>? body,
    int maxBodyBytes = kHttpSmallBodyMaxBytes,
    bool discardBody = false,
  }) async {
    _requireHttpOutsideStillAllowed();
    final request = http.Request(
      method,
      _uriFor(segments, collection: collection),
    )..headers.addAll(_headers(headers));
    if (body != null) request.bodyBytes = body;
    try {
      final response = await guardedSend(
        _client,
        request,
        timeout: timeout,
        maxBodyBytes: maxBodyBytes,
        discardBody: discardBody,
      );
      return response;
    } on HttpRedirectException catch (e) {
      throw WebDavException(WebDavErrorKind.redirect, statusCode: e.statusCode);
    } on HttpBodyTooLargeException {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    } on TimeoutException {
      throw const WebDavException(WebDavErrorKind.timeout, retryable: true);
    } on http.ClientException catch (e) {
      throw _mapTransportError(e);
    } on Exception catch (e) {
      if (_isTransportError(e)) throw _mapTransportError(e);
      rethrow;
    }
  }

  static bool _isTransportError(Object error) {
    final type = error.runtimeType.toString();
    return type.contains('Socket') ||
        type.contains('Handshake') ||
        type.contains('Certificate') ||
        type.contains('Tls') ||
        type.contains('Http');
  }

  /// Mappa errori di trasporto (socket/TLS/handshake/certificato) senza
  /// mai includere messaggio, URL o credenziali nell'eccezione.
  static WebDavException _mapTransportError(Object error) {
    if (error is WebDavException) return error;
    if (error is TimeoutException) {
      return const WebDavException(WebDavErrorKind.timeout, retryable: true);
    }
    if (_isTlsError(error)) {
      return const WebDavException(WebDavErrorKind.tls);
    }
    return const WebDavException(WebDavErrorKind.network, retryable: true);
  }

  /// Vero solo se TLS/handshake/certificato compaiono nel TIPO
  /// dell'errore o come parola nel messaggio ripulito da URL, host e
  /// stringhe quotate: un host `tls.example.com` o un path `/ssl/` in un
  /// errore di rete non devono diventare un errore TLS (falso positivo
  /// che fermerebbe la sync come non retryable).
  static bool _isTlsError(Object error) {
    final type = error.runtimeType.toString().toLowerCase();
    if (type.contains('handshake') ||
        type.contains('certificate') ||
        type.contains('tls') ||
        type.contains('ssl')) {
      return true;
    }
    var message = error.toString().toLowerCase();
    // ClientException accoda ", uri=<url>": da lì in poi è solo URL.
    final uriAt = message.indexOf(', uri=');
    if (uriAt >= 0) message = message.substring(0, uriAt);
    message = message
        // URL completi (host/path possono contenere tls/ssl/certificate).
        .replaceAll(_urlInMessagePattern, ' ')
        // Stringhe quotate: host lookup, nomi file, realm ecc.
        .replaceAll(_singleQuotedPattern, ' ')
        .replaceAll(_doubleQuotedPattern, ' ')
        // Token con slash: path (anche senza schema), non parole.
        .replaceAll(_slashTokenPattern, ' ');
    // Parola intera, non sottostringa di un hostname/token più lungo:
    // i caratteri adiacenti non possono essere quelli di un host o di
    // un identificatore (lettere, cifre, '.', '-', '_'). Sono ammesse
    // le forme versionate tlsv1.2/ssl3 e i composti con '_' dopo la
    // parola chiave (certificate_verify_failed).
    return _tlsWordPattern.hasMatch(message);
  }

  static WebDavException _fromResponse(
    int statusCode,
    Map<String, String> headers,
  ) {
    if (statusCode == 401) {
      final challenge = (headers['www-authenticate'] ?? '').toLowerCase();
      if (challenge.contains('digest') && !challenge.contains('basic')) {
        return const WebDavException(
          WebDavErrorKind.digestOnly,
          statusCode: 401,
        );
      }
    }
    return WebDavException.fromStatus(
      statusCode,
      retryAfterHeader: headers['retry-after'],
    );
  }

  void _requireSuccess(http.Response response, Set<int> ok) {
    if (ok.contains(response.statusCode)) return;
    throw _fromResponse(response.statusCode, response.headers);
  }

  void _requireSegments(List<String> segments) {
    if (segments.isEmpty) {
      throw const WebDavException(WebDavErrorKind.invalidConfig);
    }
  }

  // --- Capacità ------------------------------------------------------------

  Future<WebDavCapabilities> options({List<String> segments = const []}) async {
    final response = await _send(
      'OPTIONS',
      segments,
      collection: segments.isEmpty,
      discardBody: true,
    );
    _requireSuccess(response, const {200, 204});
    Set<String> split(String? header) => {
      if (header != null)
        for (final part in header.split(','))
          if (part.trim().isNotEmpty) part.trim().toUpperCase(),
    };
    final caps = WebDavCapabilities(
      davClasses: split(response.headers['dav']),
      allowedMethods: split(response.headers['allow']),
    );
    if (caps.davClasses.isEmpty && caps.allowedMethods.isEmpty) {
      throw const WebDavException(WebDavErrorKind.notWebDav);
    }
    if (!caps.supportsPropfind || !caps.supportsMove) {
      throw const WebDavException(WebDavErrorKind.notWebDav);
    }
    return caps;
  }

  /// Quota RFC 4331 via PROPFIND Depth 0; null se non esposta.
  Future<({int? usedBytes, int? availableBytes})> quota({
    List<String> segments = const [],
  }) async {
    final entries = await propfind(segments, depth: 0, quota: true);
    final entry = entries.isEmpty ? null : entries.first;
    return (
      usedBytes: entry?.quotaUsedBytes,
      availableBytes: entry?.quotaAvailableBytes,
    );
  }

  /// Test reale di precondizione (§10): PUT con `If-Match` volutamente
  /// sbagliato su un file di prova. 412 = supportate; 2xx = il server le
  /// ignora. Il file di prova viene sempre rimosso.
  Future<bool> verifyPreconditions({List<String> segments = const []}) async {
    final probe = [...segments, 'probe.scripta-tmp-${_randomSuffix()}'];
    await putBytes(probe, utf8.encode('scripta'), contentType: 'text/plain');
    try {
      await putBytes(
        probe,
        utf8.encode('scripta'),
        contentType: 'text/plain',
        ifMatch: '"scripta-deliberately-wrong"',
      );
      return false; // 2xx: precondizione ignorata
    } on WebDavException catch (e) {
      if (e.kind == WebDavErrorKind.preconditionFailed) return true;
      rethrow;
    } finally {
      try {
        await delete(probe);
      } on WebDavException {
        // Cleanup best-effort: un probe residuo è innocuo e riconoscibile.
      } on WebDavConnectException {
        // Blocco http-nome riattivato: il cleanup non parte in
        // chiaro e non maschera l'esito del test.
      }
    }
  }

  String _randomSuffix() =>
      List.generate(16, (_) => _random.nextInt(16).toRadixString(16)).join();

  // --- PROPFIND --------------------------------------------------------------

  static const String _propfindBody =
      '<?xml version="1.0" encoding="utf-8"?>'
      '<propfind xmlns="DAV:"><prop>'
      '<resourcetype/><getetag/><getcontentlength/>'
      '<getlastmodified/><getcontenttype/>'
      '</prop></propfind>';
  static const String _propfindQuotaBody =
      '<?xml version="1.0" encoding="utf-8"?>'
      '<propfind xmlns="DAV:"><prop>'
      '<resourcetype/><getetag/><getcontentlength/>'
      '<getlastmodified/><getcontenttype/>'
      '<quota-used-bytes/><quota-available-bytes/>'
      '</prop></propfind>';

  /// PROPFIND Depth 0 o 1 (mai infinity, §6.1), proprietà esplicite.
  /// Gli href fuori da origine/base vengono scartati dopo validazione:
  /// un href ostile non deve mai diventare un percorso (§7).
  Future<List<WebDavEntry>> propfind(
    List<String> segments, {
    int depth = 1,
    bool quota = false,
  }) async {
    if (depth != 0 && depth != 1) {
      throw const WebDavException(WebDavErrorKind.invalidConfig);
    }
    final response = await _send(
      'PROPFIND',
      segments,
      // Slash finale solo sulle collection: su un file alcuni server
      // rispondono 301, che qui è (giustamente) un errore.
      collection: depth == 1 || segments.isEmpty,
      headers: {
        'depth': '$depth',
        'content-type': 'application/xml; charset=utf-8',
      },
      body: utf8.encode(quota ? _propfindQuotaBody : _propfindBody),
      maxBodyBytes: kWebDavPropfindMaxBytes,
    );
    if (response.statusCode == 200) {
      // HTML di un server non-WebDAV (§10).
      throw const WebDavException(WebDavErrorKind.notWebDav, statusCode: 200);
    }
    _requireSuccess(response, const {207});
    return _parseMultiStatus(response.bodyBytes, segments, depth);
  }

  /// Entry singola o null se assente (404).
  Future<WebDavEntry?> stat(List<String> segments) async {
    try {
      final entries = await propfind(segments, depth: 0);
      return entries.isEmpty ? null : entries.first;
    } on WebDavException catch (e) {
      if (e.isNotFound) return null;
      rethrow;
    }
  }

  List<WebDavEntry> _parseMultiStatus(
    List<int> bodyBytes,
    List<String> requestedSegments,
    int depth,
  ) {
    final String text;
    try {
      text = utf8.decode(bodyBytes);
    } on FormatException {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    }
    // XXE/billion laughs: DOCTYPE ed entità sono rifiutati prima del
    // parser; package:xml non risolve entità esterne, ma un DOCTYPE in
    // un 207 è comunque fuori contratto.
    _rejectDoctypeInProlog(text);
    // Corpo grande: pre-scan strutturale a eventi prima del DOM, così
    // un 207 ostile (milioni di elementi/attributi, nesting profondo,
    // nodi testo enormi) abortisce sui tetti senza costruire l'albero.
    // Sotto soglia il percorso DOM è invariato.
    if (bodyBytes.length > kWebDavXmlPreScanThresholdBytes) {
      _preScanMultiStatus(text);
    }
    final XmlDocument document;
    try {
      document = XmlDocument.parse(text);
    } on XmlException {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    }
    final root = document.rootElement;
    if (root.name.local != 'multistatus') {
      throw const WebDavException(WebDavErrorKind.notWebDav);
    }
    final responses = root.childElements.where(
      (e) => e.name.local == 'response',
    );
    final entries = <WebDavEntry>[];
    final seen = <String, WebDavEntry>{};
    for (final response in responses) {
      if (entries.length >= kWebDavMaxEntries) {
        throw const WebDavException(WebDavErrorKind.invalidResponse);
      }
      final entry = _parseResponse(response, requestedSegments);
      if (entry == null) continue;
      if (!_isBoundToRequest(entry.segments, requestedSegments, depth)) {
        continue;
      }
      // Href duplicato: identico in tutto = doppione innocuo, si tiene
      // una copia; con proprietà diverse è ambiguo (quale ETag/size/
      // tipo è vero?) e la risposta intera si rifiuta, mai "vince il
      // primo" in silenzio su input non fidato.
      final key = entry.segments.join('/');
      final previous = seen[key];
      if (previous == null) {
        seen[key] = entry;
        entries.add(entry);
      } else if (!_sameEntry(previous, entry)) {
        throw const WebDavException(WebDavErrorKind.invalidResponse);
      }
    }
    return entries;
  }

  static bool _sameEntry(WebDavEntry a, WebDavEntry b) =>
      a.isCollection == b.isCollection &&
      sameETag(a.etag, b.etag) &&
      a.size == b.size &&
      a.lastModified == b.lastModified &&
      a.contentType == b.contentType &&
      a.quotaUsedBytes == b.quotaUsedBytes &&
      a.quotaAvailableBytes == b.quotaAvailableBytes;

  static bool _isBoundToRequest(
    List<String> entry,
    List<String> requested,
    int depth,
  ) {
    if (entry.length < requested.length) return false;
    for (var i = 0; i < requested.length; i++) {
      if (entry[i] != requested[i]) return false;
    }
    return depth == 0
        ? entry.length == requested.length
        : entry.length <= requested.length + 1;
  }

  /// DOCTYPE/ENTITY rifiutati solo nel prologo (prima della radice).
  static void _rejectDoctypeInProlog(String text) {
    var i = 0;
    while (i < text.length) {
      final open = text.indexOf('<', i);
      if (open < 0) return;
      if (text.startsWith('<?', open)) {
        final close = text.indexOf('?>', open);
        if (close < 0) return;
        i = close + 2;
      } else if (text.startsWith('<!--', open)) {
        final close = text.indexOf('-->', open);
        if (close < 0) return;
        i = close + 3;
      } else if (text.startsWith('<!', open)) {
        throw const WebDavException(WebDavErrorKind.invalidResponse);
      } else {
        return;
      }
    }
  }

  /// Pre-scan a eventi di un 207 grande: tetti strutturali con abort
  /// rapido ([WebDavErrorKind.invalidResponse]) appena uno è superato,
  /// senza costruire il DOM. Ogni evento che diventerebbe un nodo DOM
  /// (elemento, testo, CDATA, commento, PI) conta nello stesso budget
  /// [kWebDavXmlMaxStartElements]: milioni di CDATA/testo piccoli
  /// gonfierebbero il DOM come gli elementi, e il CDATA spezza anche i
  /// nodi testo. Nomi elemento/attributo e valori attributo hanno lo
  /// stesso tetto di lunghezza singola del testo (nei 207 reali gli
  /// attributi sono quasi solo xmlns). Rifiuta DOCTYPE ovunque
  /// compaia. I documenti accettati proseguono sul DOM invariato.
  /// Errori di parsing XML nel pre-scan = stessa invalidResponse del
  /// DOM.
  static void _preScanMultiStatus(String text) {
    const invalid = WebDavException(WebDavErrorKind.invalidResponse);
    var nodes = 0;
    var attributesTotal = 0;
    var depth = 0;
    void countNode() {
      nodes++;
      if (nodes > kWebDavXmlMaxStartElements) throw invalid;
    }

    void checkNodeLength(int length) {
      if (length > kWebDavXmlMaxTextNodeLength) throw invalid;
    }

    void countAttributes(List<XmlEventAttribute> attributes) {
      if (attributes.length > kWebDavXmlMaxAttributesPerElement) {
        throw invalid;
      }
      attributesTotal += attributes.length;
      if (attributesTotal > kWebDavXmlMaxAttributesTotal) throw invalid;
      for (final attribute in attributes) {
        checkNodeLength(attribute.name.length);
        checkNodeLength(attribute.value.length);
      }
    }

    try {
      for (final event in parseEvents(text)) {
        switch (event) {
          case XmlStartElementEvent():
            countNode();
            if (depth + 1 > kWebDavXmlMaxDepth) throw invalid;
            checkNodeLength(event.name.length);
            countAttributes(event.attributes);
            if (!event.isSelfClosing) depth++;
          case XmlEndElementEvent():
            checkNodeLength(event.name.length);
            if (depth > 0) depth--;
          case XmlTextEvent():
            countNode();
            checkNodeLength(event.value.length);
          case XmlCDATAEvent():
            countNode();
            checkNodeLength(event.value.length);
          case XmlCommentEvent():
            countNode();
            checkNodeLength(event.value.length);
          case XmlProcessingEvent():
            countNode();
            checkNodeLength(event.target.length + event.value.length);
          case XmlDeclarationEvent():
            countAttributes(event.attributes);
          case XmlDoctypeEvent():
            throw invalid;
          default:
            // Eventi futuri/ignoti: nessun tetto noto, il DOM decide.
            break;
        }
      }
    } on WebDavException {
      rethrow;
    } on XmlException {
      throw invalid;
    }
  }

  WebDavEntry? _parseResponse(
    XmlElement response,
    List<String> requestedSegments,
  ) {
    String? childText(XmlElement parent, String local) {
      for (final child in parent.childElements) {
        if (child.name.local == local) return child.innerText.trim();
      }
      return null;
    }

    final href = childText(response, 'href');
    if (href == null || href.isEmpty || href.length > 4096) return null;
    final segments = _confineHref(href);
    if (segments == null) return null; // fuori base/origine: scartato

    // Solo propstat 200: le proprietà 404 (quota assente ecc.) si ignorano.
    XmlElement? prop;
    for (final propstat in response.childElements) {
      if (propstat.name.local != 'propstat') continue;
      final status = childText(propstat, 'status') ?? '';
      if (!_propstatOkPattern.hasMatch(status)) continue;
      for (final child in propstat.childElements) {
        if (child.name.local == 'prop') prop = child;
      }
    }
    if (prop == null) return null;

    var isCollection = false;
    int? size;
    int? quotaUsed;
    int? quotaAvailable;
    String? etag;
    String? contentType;
    DateTime? lastModified;
    for (final child in prop.childElements) {
      final value = child.innerText.trim();
      switch (child.name.local) {
        case 'resourcetype':
          isCollection = child.childElements.any(
            (e) => e.name.local == 'collection',
          );
        case 'getetag':
          // getetag può arrivare senza virgolette (WsgiDAV/mod_dav):
          // si salva solo la forma canonica (webdav_etag.dart).
          etag = normalizeETag(value);
        case 'getcontentlength':
          size = _nonNegativeInt(value);
        case 'getcontenttype':
          // Tetto ingestione: enorme o con controlli = null, mai
          // troncato (un content-type ostile non si persiste/usa).
          contentType =
              value.isEmpty ||
                  value.length > kWebDavContentTypeMaxLength ||
                  value.codeUnits.any((u) => u < 0x20 || u == 0x7f)
              ? null
              : value;
        case 'getlastmodified':
          lastModified = _parseHttpDate(value);
        case 'quota-used-bytes':
          quotaUsed = _quotaBytes(value);
        case 'quota-available-bytes':
          // RFC 4331: negativo = illimitato/sconosciuto -> null.
          quotaAvailable = _quotaBytes(value);
      }
    }
    return WebDavEntry(
      segments: segments,
      isCollection: isCollection,
      etag: etag,
      size: size,
      lastModified: lastModified,
      contentType: contentType,
      quotaUsedBytes: quotaUsed,
      quotaAvailableBytes: quotaAvailable,
    );
  }

  /// Confinamento href (§7): stesso scheme/host/porta della base, path
  /// sotto la base, percent-decode una sola volta, niente segmenti
  /// `.`/`..`/separatori dopo la decodifica. Null = scarta.
  List<String>? _confineHref(String href) {
    final uri = Uri.tryParse(href);
    if (uri == null || uri.hasQuery || uri.hasFragment) return null;
    if (uri.hasScheme) {
      if (uri.scheme != _base.scheme ||
          uri.host.toLowerCase() != _base.host.toLowerCase() ||
          uri.port != _base.port ||
          uri.userInfo.isNotEmpty) {
        return null;
      }
    } else if (uri.hasAuthority) {
      return null; // //host/path: origine diversa per costruzione
    }
    final List<String> decoded;
    try {
      decoded = uri.pathSegments;
    } on FormatException {
      return null;
    }
    final baseSegments = _baseSegments;
    final pathSegments = decoded.where((s) => s.isNotEmpty).toList();
    if (pathSegments.length < baseSegments.length) return null;
    for (var i = 0; i < baseSegments.length; i++) {
      if (pathSegments[i] != baseSegments[i]) return null;
    }
    final relative = pathSegments.sublist(baseSegments.length);
    for (final segment in relative) {
      if (segment == '.' ||
          segment == '..' ||
          segment.contains('/') ||
          segment.contains(r'\') ||
          segment.runes.any((r) => r < 0x20 || r == 0x7f)) {
        return null;
      }
    }
    return relative;
  }

  static int? _nonNegativeInt(String value) {
    final parsed = int.tryParse(value);
    return (parsed != null && parsed >= 0) ? parsed : null;
  }

  /// Quota entro tetto ingestione; oltre/negativa/non numerica = null.
  static int? _quotaBytes(String value) {
    final parsed = int.tryParse(value);
    return (parsed != null && parsed >= 0 && parsed <= kWebDavQuotaMaxBytes)
        ? parsed
        : null;
  }

  static DateTime? _parseHttpDate(String value) {
    final match = _httpDatePattern.firstMatch(value);
    if (match == null) return null;
    const months = {
      'Jan': 1,
      'Feb': 2,
      'Mar': 3,
      'Apr': 4,
      'May': 5,
      'Jun': 6,
      'Jul': 7,
      'Aug': 8,
      'Sep': 9,
      'Oct': 10,
      'Nov': 11,
      'Dec': 12,
    };
    final month = months[match.group(2)];
    if (month == null) return null;
    return DateTime.utc(
      int.parse(match.group(3)!),
      month,
      int.parse(match.group(1)!),
      int.parse(match.group(4)!),
      int.parse(match.group(5)!),
      int.parse(match.group(6)!),
    );
  }

  // --- GET -------------------------------------------------------------------

  /// GET in memoria con tetto esplicito (note, manifest). Con
  /// [ifNoneMatch] forte, un 304 torna come `notModified` (§3 no-op).
  Future<WebDavBytesDownload> getBytes(
    List<String> segments, {
    required int maxBytes,
    String? ifNoneMatch,
  }) async {
    _requireSegments(segments);
    final strong = strongETagOrNull(ifNoneMatch);
    final response = await _send(
      'GET',
      segments,
      headers: {'if-none-match': ?strong},
      maxBodyBytes: maxBytes,
    );
    if (response.statusCode == 304) {
      if (strong == null) {
        throw const WebDavException(
          WebDavErrorKind.invalidResponse,
          statusCode: 304,
        );
      }
      return WebDavBytesDownload(
        bytes: Uint8List(0),
        etag: normalizeETag(response.headers['etag']) ?? strong,
        notModified: true,
      );
    }
    _requireSuccess(response, const {200});
    return WebDavBytesDownload(
      bytes: response.bodyBytes,
      etag: normalizeETag(response.headers['etag']),
      notModified: false,
    );
  }

  /// GET streaming (allegati): stream guardato con tetto e scadenze.
  Future<WebDavStreamDownload> download(
    List<String> segments, {
    required int maxBytes,
    String? ifNoneMatch,
    Duration idleTimeout = const Duration(seconds: 60),
    Duration totalTimeout = const Duration(hours: 2),
  }) async {
    _requireSegments(segments);
    _requireHttpOutsideStillAllowed();
    final strong = strongETagOrNull(ifNoneMatch);
    final request = http.Request('GET', _uriFor(segments))
      ..followRedirects = false
      ..maxRedirects = 0
      ..headers.addAll(_headers({'if-none-match': ?strong}));
    final http.StreamedResponse response;
    try {
      response = await _client.send(request).timeout(timeout);
    } on TimeoutException {
      throw const WebDavException(WebDavErrorKind.timeout, retryable: true);
    } on http.ClientException catch (e) {
      throw _mapTransportError(e);
    } on Exception catch (e) {
      if (_isTransportError(e)) throw _mapTransportError(e);
      rethrow;
    }
    if (isHttpRedirectStatus(response.statusCode)) {
      unawaited(response.stream.listen(null).cancel());
      throw WebDavException(
        WebDavErrorKind.redirect,
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode == 304) {
      unawaited(response.stream.listen(null).cancel());
      if (strong == null) {
        throw const WebDavException(
          WebDavErrorKind.invalidResponse,
          statusCode: 304,
        );
      }
      return WebDavStreamDownload(
        stream: const Stream.empty(),
        etag: normalizeETag(response.headers['etag']) ?? strong,
        contentLength: 0,
        notModified: true,
      );
    }
    if (response.statusCode != 200) {
      unawaited(response.stream.listen(null).cancel());
      throw _fromResponse(response.statusCode, response.headers);
    }
    final declared = response.contentLength;
    if (declared != null && declared > maxBytes) {
      unawaited(response.stream.listen(null).cancel());
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    }
    return WebDavStreamDownload(
      stream:
          guardedByteStream(
            response.stream,
            maxBytes: maxBytes,
            idleTimeout: idleTimeout,
            totalTimeout: totalTimeout,
            statusCode: response.statusCode,
          ).transform(
            StreamTransformer<List<int>, List<int>>.fromHandlers(
              handleError: (error, stackTrace, sink) {
                sink.addError(
                  error is HttpBodyTooLargeException
                      ? const WebDavException(WebDavErrorKind.invalidResponse)
                      : _mapTransportError(error),
                  stackTrace,
                );
                sink.close();
              },
            ),
          ),
      etag: normalizeETag(response.headers['etag']),
      contentLength: declared,
      notModified: false,
    );
  }

  // --- PUT / MOVE / DELETE / MKCOL --------------------------------------------

  Map<String, String> _preconditionHeaders({
    String? ifMatch,
    bool ifNoneMatchStar = false,
  }) {
    final strong = strongETagOrNull(ifMatch);
    return {
      // ETag debole: header omesso di proposito (§10), mai inviato.
      'if-match': ?strong,
      if (ifNoneMatchStar) 'if-none-match': '*',
    };
  }

  /// PUT byte in memoria; restituisce l'ETag di risposta se presente.
  Future<String?> putBytes(
    List<String> segments,
    List<int> bytes, {
    String contentType = 'application/octet-stream',
    String? ifMatch,
    bool ifNoneMatchStar = false,
  }) async {
    _requireSegments(segments);
    final response = await _send(
      'PUT',
      segments,
      headers: {
        'content-type': contentType,
        ..._preconditionHeaders(
          ifMatch: ifMatch,
          ifNoneMatchStar: ifNoneMatchStar,
        ),
      },
      body: bytes,
      discardBody: true,
    );
    _requireSuccess(response, const {200, 201, 204});
    return normalizeETag(response.headers['etag']);
  }

  /// PUT streaming con `Content-Length` obbligatorio (niente chunked:
  /// nginx dav lo rifiuta, §3).
  Future<String?> putStream(
    List<String> segments,
    Stream<List<int>> stream, {
    required int contentLength,
    String contentType = 'application/octet-stream',
    String? ifMatch,
    bool ifNoneMatchStar = false,
    Duration uploadTimeout = const Duration(hours: 2),
  }) async {
    _requireSegments(segments);
    if (contentLength < 0) {
      throw const WebDavException(WebDavErrorKind.invalidConfig);
    }
    // Prima di ascoltare la sorgente: a restrizione riattivata lo stream
    // locale non viene nemmeno consumato.
    _requireHttpOutsideStillAllowed();
    final request = http.StreamedRequest('PUT', _uriFor(segments))
      ..followRedirects = false
      ..maxRedirects = 0
      ..contentLength = contentLength
      ..headers.addAll(
        _headers({
          'content-type': contentType,
          ..._preconditionHeaders(
            ifMatch: ifMatch,
            ifNoneMatchStar: ifNoneMatchStar,
          ),
        }),
      );
    // Conteggio byte contro il dichiarato: stream locale rotto o
    // byte != dichiarati = errore LOCALE distinto. Su errore locale si
    // chiude il sink SENZA addError: l'errore non deve rientrare dalla
    // connessione travestito da errore di rete (e la classificazione
    // non deve dipendere da una race tra callback).
    //
    // La subscription alla sorgente è CONSERVATA e cancellata in ogni
    // esito: risposta precoce del server (401 prima che la sorgente
    // finisca), over-length, errore, timeout. Senza, una sorgente
    // lenta/infinita continuerebbe a produrre (e a scrivere nel sink)
    // dopo che putStream è già tornato.
    var sent = 0;
    Object? localError;
    var sourceSettled = false;
    StreamSubscription<List<int>>? subscription;

    void stopSource() {
      final sub = subscription;
      subscription = null;
      if (sub != null) sub.cancel().ignore();
    }

    void closeSink() {
      // Il sink può essere già chiuso dalla finalizzazione della
      // richiesta se il server ha risposto presto: non è un errore.
      try {
        request.sink.close().ignore();
      } on StateError {
        // Già chiuso.
      }
    }

    // Niente asFuture() sulla subscription: sovrascriverebbe
    // onDone/onError qui sotto.
    subscription = stream.listen(
      (chunk) {
        if (sourceSettled) return;
        sent += chunk.length;
        if (sent > contentLength) {
          // Over-length: ferma subito la sorgente (può essere
          // infinita) e chiudi il sink, così la richiesta si chiude
          // invece di restare appesa in attesa di byte che non
          // manderemo mai.
          localError ??= StateError('upload oltre Content-Length');
          sourceSettled = true;
          stopSource();
          closeSink();
          return;
        }
        try {
          request.sink.add(chunk);
        } on StateError {
          // Sink già chiuso (risposta precoce): la sorgente si ferma,
          // l'esito lo decide la risposta, non questo add.
          sourceSettled = true;
          stopSource();
        }
      },
      onError: (Object e) {
        if (sourceSettled) return;
        sourceSettled = true;
        localError ??= e;
        closeSink();
      },
      onDone: () {
        if (sourceSettled) return;
        sourceSettled = true;
        if (sent != contentLength) {
          localError ??= StateError('upload sotto Content-Length');
        }
        closeSink();
      },
      cancelOnError: true,
    );
    // Consegna sincrona durante listen(): subscription non era ancora
    // assegnata quando stopSource è stato chiamato.
    if (sourceSettled) stopSource();

    final http.Response response;
    try {
      response = await guardedSend(
        _client,
        request,
        timeout: uploadTimeout,
        discardBody: true,
      );
    } catch (e) {
      stopSource();
      // Un redirect è una risposta del server: vince su un eventuale
      // errore locale concomitante, come uno status d'errore.
      if (e is HttpRedirectException) {
        throw WebDavException(
          WebDavErrorKind.redirect,
          statusCode: e.statusCode,
        );
      }
      if (localError != null) {
        throw const WebDavException(WebDavErrorKind.localError);
      }
      if (e is TimeoutException) {
        throw const WebDavException(WebDavErrorKind.timeout, retryable: true);
      }
      if (e is http.ClientException || _isTransportError(e)) {
        throw _mapTransportError(e);
      }
      rethrow;
    }
    stopSource();
    // Lo status del server vince sull'errore locale: un 401/413/507
    // precoce (sorgente ancora in corso, conteggio incompleto) è
    // l'errore vero e azionabile, non un localError generico. Solo un
    // 2xx con byte != dichiarati o sorgente rotta è localError.
    _requireSuccess(response, const {200, 201, 204});
    if (localError != null || sent != contentLength) {
      throw const WebDavException(WebDavErrorKind.localError);
    }
    return normalizeETag(response.headers['etag']);
  }

  /// Scrittura atomica (§4): temp nella stessa cartella di destinazione,
  /// poi MOVE `Overwrite: T`. [ifMatch]/[ifNoneMatchStar] si riferiscono
  /// alla destinazione (verificati lato client, vedi _checkDestination).
  /// Su errore il temp viene rimosso.
  Future<String?> putBytesAtomically(
    List<String> segments,
    List<int> bytes, {
    String contentType = 'application/octet-stream',
    String? ifMatch,
    bool ifNoneMatchStar = false,
    FutureOr<void> Function()? beforeMove,
  }) async {
    final temp = _tempSibling(segments);
    try {
      await putBytes(temp, bytes, contentType: contentType);
      await _checkDestination(segments, ifMatch, ifNoneMatchStar);
      // Ultima verifica prima del MOVE, DOPO il check di destinazione
      // (che è rete e può durare): identità ancora corrente, hash tee
      // del blob. Se lancia, il temp viene rimosso e la destinazione
      // resta intatta.
      await beforeMove?.call();
      return await move(temp, segments);
    } catch (_) {
      await _deleteQuietly(temp);
      rethrow;
    }
  }

  Future<String?> putStreamAtomically(
    List<String> segments,
    Stream<List<int>> stream, {
    required int contentLength,
    String contentType = 'application/octet-stream',
    String? ifMatch,
    bool ifNoneMatchStar = false,
    Duration uploadTimeout = const Duration(hours: 2),
    FutureOr<void> Function()? beforeMove,
  }) async {
    final temp = _tempSibling(segments);
    try {
      await putStream(
        temp,
        stream,
        contentLength: contentLength,
        contentType: contentType,
        uploadTimeout: uploadTimeout,
      );
      await _checkDestination(segments, ifMatch, ifNoneMatchStar);
      await beforeMove?.call();
      return await move(temp, segments);
    } catch (_) {
      await _deleteQuietly(temp);
      rethrow;
    }
  }

  List<String> _tempSibling(List<String> segments) {
    if (segments.isEmpty) {
      throw const WebDavException(WebDavErrorKind.invalidConfig);
    }
    return [
      ...segments.sublist(0, segments.length - 1),
      '${segments.last}.scripta-tmp-${_randomSuffix()}',
    ];
  }

  Future<void> _deleteQuietly(List<String> segments) async {
    try {
      await delete(segments);
    } on WebDavException {
      // Best-effort: la pulizia §6.12 rimuove i temp vecchi.
    } on WebDavConnectException {
      // Blocco http-nome riattivato: niente DELETE in chiaro, il
      // temp resta alla pulizia §6.12 e l'errore originale vince.
    }
  }

  /// Verifica lato client della precondizione sulla destinazione prima
  /// del MOVE atomico: `If-Match` su MOVE valuta per RFC la SORGENTE,
  /// quindi non può chiudere la concorrenza sulla destinazione. Qui si
  /// rilegge l'ETag di destinazione subito prima del MOVE (finestra
  /// residua coperta da rilettura pre-scrittura e catena generation,
  /// §6.9). ETag debole/assente = nessuna verifica possibile.
  Future<void> _checkDestination(
    List<String> segments,
    String? ifMatch,
    bool ifNoneMatchStar,
  ) async {
    final strong = strongETagOrNull(ifMatch);
    if (strong == null && !ifNoneMatchStar) return;
    final existing = await stat(segments);
    if (ifNoneMatchStar && existing != null) {
      throw const WebDavException(
        WebDavErrorKind.preconditionFailed,
        statusCode: 412,
        retryable: true,
      );
    }
    // Confronto canonico: existing viene da PROPFIND (getetag anche
    // senza virgolette), strong dall'header/forma canonica.
    if (strong != null && !sameETag(existing?.etag, strong)) {
      throw const WebDavException(
        WebDavErrorKind.preconditionFailed,
        statusCode: 412,
        retryable: true,
      );
    }
  }

  /// MOVE con `Destination` assoluto same-origin sotto la base e
  /// `Overwrite: T`. [ifMatch]/[ifNoneMatchStar] sono precondizioni
  /// RFC sulla risorsa sorgente; per la scrittura atomica con
  /// precondizione sulla destinazione usare i `put*Atomically`.
  /// Restituisce l'ETag di risposta se il server lo fornisce.
  Future<String?> move(
    List<String> source,
    List<String> destination, {
    String? ifMatch,
    bool ifNoneMatchStar = false,
  }) async {
    _requireSegments(source);
    _requireSegments(destination);
    // Mai su sé stessa, su un discendente (ciclo) o su un ANTENATO:
    // con Overwrite: T spostare `a/b` su `a` cancellerebbe l'intero
    // sottoalbero di `a`, sorgente compresa. In pratica: se uno dei
    // due percorsi è prefisso dell'altro, è rifiutato prima della rete.
    final common = source.length < destination.length
        ? source.length
        : destination.length;
    var sharedPrefix = true;
    for (var i = 0; i < common; i++) {
      if (source[i] != destination[i]) sharedPrefix = false;
    }
    if (sharedPrefix) {
      throw const WebDavException(WebDavErrorKind.invalidConfig);
    }
    final destinationUri = _uriFor(destination);
    final response = await _send(
      'MOVE',
      source,
      headers: {
        'destination': destinationUri.toString(),
        'overwrite': 'T',
        ..._preconditionHeaders(
          ifMatch: ifMatch,
          ifNoneMatchStar: ifNoneMatchStar,
        ),
      },
      discardBody: true,
    );
    _requireSuccess(response, const {200, 201, 204});
    return normalizeETag(response.headers['etag']);
  }

  Future<void> delete(List<String> segments, {String? ifMatch}) async {
    _requireSegments(segments);
    final response = await _send(
      'DELETE',
      segments,
      headers: _preconditionHeaders(ifMatch: ifMatch),
      discardBody: true,
    );
    if (response.statusCode == 202) {
      throw const WebDavException(
        WebDavErrorKind.serverError,
        statusCode: 202,
        retryable: true,
      );
    }
    _requireSuccess(response, const {200, 204});
  }

  /// True se cancellato, false se già assente.
  Future<bool> deleteIfExists(List<String> segments) async {
    try {
      await delete(segments);
      return true;
    } on WebDavException catch (e) {
      if (e.isNotFound) return false;
      rethrow;
    }
  }

  /// MKCOL singolo livello; 405 = già esiste. True se creata.
  Future<bool> mkcol(List<String> segments) async {
    final response = await _send(
      'MKCOL',
      segments,
      collection: true,
      discardBody: true,
    );
    if (response.statusCode == 405) {
      final existing = await stat(segments);
      if (existing != null && existing.isCollection) return false;
      throw const WebDavException(WebDavErrorKind.httpError, statusCode: 405);
    }
    _requireSuccess(response, const {201});
    return true;
  }

  /// Crea la collection e i genitori mancanti, un livello alla volta
  /// (§6.1). 409 = genitore mancante: si sale e si riprova.
  Future<void> ensureCollection(List<String> segments) async {
    for (var depth = 0; depth <= segments.length; depth++) {
      final level = segments.sublist(0, depth);
      try {
        await mkcol(level);
      } on WebDavException catch (e) {
        if (e.kind == WebDavErrorKind.parentMissing && depth > 0) {
          await ensureCollection(segments.sublist(0, depth - 1));
          await mkcol(level);
        } else if (depth == 0 &&
            (e.kind == WebDavErrorKind.parentMissing ||
                e.kind == WebDavErrorKind.forbidden)) {
          // La base stessa può non essere creabile da noi (es. radice
          // dell'utente Nextcloud): se esiste già, PROPFIND lo conferma.
          final existing = await stat(const []);
          if (existing == null || !existing.isCollection) rethrow;
        } else {
          rethrow;
        }
      }
    }
  }

  // --- Manifest convenience ----------------------------------------------------

  static const List<String> manifestSegments = ['manifest.json'];
  static const List<String> manifestPrevSegments = ['manifest.prev.json'];

  /// GET + decode validato del manifest; null se assente (404). Con
  /// [ifNoneMatch] forte e 304 restituisce `notModified` senza decode.
  Future<
    ({
      WebDavManifest? manifest,
      String? etag,
      bool notModified,
      List<int>? rawBytes,
    })
  >
  getManifest({
    List<String> segments = manifestSegments,
    String? ifNoneMatch,
  }) async {
    final WebDavBytesDownload download;
    try {
      download = await getBytes(
        segments,
        maxBytes: kWebDavManifestMaxBytes,
        ifNoneMatch: ifNoneMatch,
      );
    } on WebDavException catch (e) {
      if (e.isNotFound) {
        return (manifest: null, etag: null, notModified: false, rawBytes: null);
      }
      rethrow;
    }
    if (download.notModified) {
      return (
        manifest: null,
        etag: download.etag,
        notModified: true,
        rawBytes: null,
      );
    }
    return (
      manifest: WebDavManifest.decode(download.bytes),
      etag: download.etag,
      notModified: false,
      rawBytes: download.bytes,
    );
  }
}
