import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../../core/utils/http_guard.dart';
import '../../../core/utils/server_url.dart';
import '../../sync/services/sync_api_service.dart';
import '../attachment_constants.dart';

/// Errore di una rotta `/api/v1/blobs/*`. Estende [SyncApiException], così
/// `SyncNotifier._authorizedRequest` riconosce un 401 e rinnova la sessione
/// esattamente come per la sync. I [code] sono quelli del contratto §4:
/// `quota_exceeded`, `file_too_large`, `unsupported_media_type`,
/// `checksum_mismatch`, `upload_not_found`, `blob_not_found`,
/// `attachments_disabled`, `rate_limited`, `insufficient_storage`...
class BlobApiException extends SyncApiException {
  BlobApiException(
    String message,
    int statusCode, {
    String? code,
    Duration? retryAfter,
  }) : super.withRetryAfter(message, statusCode, retryAfter, code: code);
}

/// `409 offset_mismatch`: l'offset inviato non coincide con quello del
/// server. [serverOffset] è il valore reale (header `Upload-Offset`).
class BlobOffsetMismatch extends BlobApiException {
  BlobOffsetMismatch(this.serverOffset)
    : super('Offset non allineato', 409, code: 'offset_mismatch');
  final int serverOffset;
}

/// Tetto assoluto client per un singolo blob (SEC-08), qualunque cosa
/// dichiari il server in config o nella riga remota: oltre, upload e
/// download vengono rifiutati/interrotti. Generoso rispetto al fallback
/// di contratto (100 MiB) per non rompere server che consentono file
/// più grandi, ma finito: un server malevolo non può riempire il disco.
const int blobAbsoluteMaxBytes = 1024 * 1024 * 1024; // 1 GiB

/// `GET /api/v1/blobs/config` (contratto §2.2). Parsing tollerante: un campo
/// mancante o non valido ripiega sul default delle costanti; i valori
/// validi sono comunque clampati a tetti assoluti (SEC-07 lato blob).
class BlobConfig {
  final bool enabled;
  final int maxFileBytes;
  final int chunkBytes;
  final int minChunkBytes;
  final int maxChunkBytes;
  final List<String> allowedMime;
  final int uploadTtlSeconds;

  const BlobConfig({
    this.enabled = true,
    this.maxFileBytes = kAttachmentMaxBytesFallback,
    this.chunkBytes = kAttachmentChunkBytesDefault,
    this.minChunkBytes = 262144,
    this.maxChunkBytes = 16 * 1024 * 1024,
    this.allowedMime = const [],
    this.uploadTtlSeconds = 86400,
  });

  static int _positiveInt(Object? v, int fallback, int max) {
    if (v is! num || !v.isFinite || v <= 0) return fallback;
    // Un frazionario sotto 1 (es. 0.5) è positivo ma tronca a 0: un cap 0
    // rifiuterebbe tutto, quindi vale il fallback (R-16).
    final n = v.toInt();
    if (n <= 0) return fallback;
    return n > max ? max : n;
  }

  factory BlobConfig.fromJson(Map<String, dynamic> json) {
    final mimes = json['allowed_mime'];
    final mimePattern = RegExp(
      r'^[a-z0-9][a-z0-9!#$&^_.+-]*/[a-z0-9][a-z0-9!#$&^_.+-]*$',
    );
    return BlobConfig(
      enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
      maxFileBytes: _positiveInt(
        json['max_file_bytes'],
        kAttachmentMaxBytesFallback,
        blobAbsoluteMaxBytes,
      ),
      chunkBytes: _positiveInt(
        json['chunk_bytes'],
        kAttachmentChunkBytesDefault,
        16 * 1024 * 1024,
      ),
      minChunkBytes: _positiveInt(
        json['min_chunk_bytes'],
        262144,
        16 * 1024 * 1024,
      ),
      maxChunkBytes: _positiveInt(
        json['max_chunk_bytes'],
        16 * 1024 * 1024,
        16 * 1024 * 1024,
      ),
      // Filtra prima di troncare (R-16): voci spazzatura in testa non
      // devono far perdere mime legittime oltre la 32ª posizione. La
      // scansione resta comunque limitata.
      allowedMime: mimes is List
          ? [
              for (final m in mimes.take(256))
                if (m is String &&
                    m.length <= 128 &&
                    mimePattern.hasMatch(m.toLowerCase()))
                  m.toLowerCase(),
            ].take(32).toList()
          : const [],
      uploadTtlSeconds: _positiveInt(
        json['upload_ttl_seconds'],
        86400,
        30 * 86400,
      ),
    );
  }
}

enum BlobUploadStatus { exists, created, resumed }

/// Esito di `POST /api/v1/blobs/upload` (contratto §4.1).
class BlobUploadSession {
  final BlobUploadStatus status;
  final String? uploadId;
  final int offset;
  final int chunkBytes;

  const BlobUploadSession({
    required this.status,
    this.uploadId,
    this.offset = 0,
    this.chunkBytes = kAttachmentChunkBytesDefault,
  });
}

/// Esito di un `PATCH` (contratto §4.3): `204` = blocco accodato,
/// `200 complete` = upload finito e blob pubblicato.
class BlobPatchResult {
  final bool complete;
  final int newOffset;
  const BlobPatchResult({required this.complete, required this.newOffset});
}

/// Download in corso: [stream] consegna i byte, [statusCode] è 200 o 206.
class BlobDownload {
  final int statusCode;
  final int? contentLength;
  final Stream<List<int>> stream;
  const BlobDownload({
    required this.statusCode,
    required this.contentLength,
    required this.stream,
  });

  bool get isPartial => statusCode == 206;
}

/// Client HTTP del piano dati degli allegati (`/api/v1/blobs/*`, contratto
/// §4). Nessuno stato: ogni metodo riceve `baseUrl` e `token`. Il client HTTP
/// è iniettabile (test con `MockClient`).
class BlobApiService {
  BlobApiService([
    http.Client? client,
    bool Function()? allowHttpOutsideLocalAllowlist,
  ]) : _ownsClient = client == null,
      _client = client ?? http.Client(),
       _allowHttpOutsideLocalAllowlist =
           allowHttpOutsideLocalAllowlist ?? (() => false),
      _downloadMaxBytes = blobAbsoluteMaxBytes,
      _downloadTotalTimeout = const Duration(hours: 2),
      _downloadIdleTimeout = idleTimeout,
      _errorBodyTimeout = _smallTimeout;

  /// Solo per i test: tetto/scadenza di download ridotti, così i limiti
  /// SEC-08 si verificano senza trasferire gigabyte o attendere ore.
  BlobApiService.withDownloadLimits({
    http.Client? client,
    required this._downloadMaxBytes,
    required this._downloadTotalTimeout,
    this._downloadIdleTimeout = idleTimeout,
    this._errorBodyTimeout = _smallTimeout,
    bool Function()? allowHttpOutsideLocalAllowlist,
  }) : _ownsClient = client == null,
       _allowHttpOutsideLocalAllowlist =
           allowHttpOutsideLocalAllowlist ?? (() => false),
       _client = client ?? http.Client();

  final http.Client _client;

  /// Opt-in http fuori dall'allowlist locale (vedi SyncApiService):
  /// letto a ogni richiesta, default restrizione attiva.
  /// L'autorizzazione resta il gate unico del provider prima di ogni
  /// trasferimento.
  final bool Function() _allowHttpOutsideLocalAllowlist;
  final bool _ownsClient;
  bool _closed = false;

  /// Tetto assoluto e scadenza totale del download (SEC-08). Iniettabili
  /// solo per i test: in produzione valgono i default.
  final int _downloadMaxBytes;
  final Duration _downloadTotalTimeout;
  final Duration _downloadIdleTimeout;

  /// Scadenza totale per il corpo d'errore di un download (R-05).
  final Duration _errorBodyTimeout;

  /// Timeout dell'intero blocco (deve restare ben sotto i 100 s di un proxy).
  /// Un'unica scadenza per invio + risposta (SEC-15).
  static const Duration chunkTimeout = Duration(seconds: 90);

  /// Nessun byte per questo tempo ⇒ errore (download).
  static const Duration idleTimeout = Duration(seconds: 30);

  static const Duration _smallTimeout = Duration(seconds: 15);

  void close() {
    if (!_ownsClient || _closed) return;
    _closed = true;
    _client.close();
  }

  // ---- utilità ----------------------------------------------------------

  String _cleanUrl(String baseUrl) {
    try {
      return cleanServerUrl(
        baseUrl,
        allowHttpOutsideLocalAllowlist: _allowHttpOutsideLocalAllowlist(),
      );
    } on ServerUrlException catch (e) {
      final blockedBySetting =
          e.problem == ServerUrlProblem.insecure &&
          isValidHttpOutsideLocalAllowlistUrl(baseUrl);
      throw BlobApiException(
        blockedBySetting
            ? 'Connessione http fuori dalla rete locale bloccata '
                  'dalla restrizione attiva'
            : e.problem == ServerUrlProblem.insecure
            ? 'Connessione non sicura non consentita'
            : 'URL del server non valido',
        400,
        code: blockedBySetting
            ? SyncApiException.httpBlockedBySettingCode
            : SyncApiException.invalidServerUrlCode,
      );
    }
  }

  static Map<String, String> _headers(String token, {String? contentType}) {
    final headers = <String, String>{
      'X-Scripta-Client': SyncApiService.clientHeaderValue,
      'Authorization': 'Bearer $token',
    };
    if (contentType != null) headers['Content-Type'] = contentType;
    return headers;
  }

  static int? _headerInt(Map<String, String> headers, String name) =>
      int.tryParse((headers[name.toLowerCase()] ?? '').trim());

  /// Invia con le guardie di trasporto (SEC-01/SEC-02): nessun redirect
  /// seguito, tetto sui byte del corpo e scadenza che interrompe davvero
  /// la lettura. [TimeoutException] e gli errori di trasporto restano tali.
  Future<http.Response> _send(
    http.BaseRequest request, {
    required Duration timeout,
  }) async {
    try {
      return await guardedSend(_client, request, timeout: timeout);
    } on HttpRedirectException catch (e) {
      throw BlobApiException(
        SyncApiService.redirectRefusedMessage,
        e.statusCode,
        code: 'redirect_refused',
      );
    } on HttpBodyTooLargeException {
      throw BlobApiException(
        'Risposta del server non valida',
        502,
        code: 'response_too_large',
      );
    }
  }

  static http.Request _request(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    String? body,
  }) {
    final request = http.Request(method, uri);
    if (headers != null) request.headers.addAll(headers);
    if (body != null) request.body = body;
    return request;
  }

  // ---- validazione parametri (SEC-07 lato blob) --------------------------
  // Valori evidentemente impossibili vengono rifiutati PRIMA che parta
  // qualsiasi richiesta: sha non esadecimale, dimensioni/offset fuori
  // intervallo, id di upload con controlli o abnormi, token vuoto.

  static final RegExp _shaPattern = RegExp(r'^[0-9a-f]{64}$');

  static void _requireToken(String token) {
    if (token.trim().isEmpty) {
      throw BlobApiException('Sessione non valida', 401, code: 'unauthorized');
    }
  }

  static void _requireSha256(String sha256) {
    if (!_shaPattern.hasMatch(sha256)) {
      throw BlobApiException(
        'Identificativo del file non valido',
        400,
        code: 'invalid_sha256',
      );
    }
  }

  static void _requireUploadId(String uploadId) {
    final valid =
        uploadId.isNotEmpty &&
        uploadId.length <= 256 &&
        uploadId.runes.every((r) => r > 0x20 && r != 0x7f);
    if (!valid) {
      throw BlobApiException(
        'Sessione di upload non valida',
        400,
        code: 'invalid_upload_id',
      );
    }
  }

  /// Converte una risposta di errore nell'eccezione tipizzata. Non restituisce
  /// mai: lancia sempre.
  static Never _throwFor(http.Response response) {
    // SEC-13: testo server sanificato/troncato, codice solo se ha la forma
    // stabile attesa. L'estrazione è tollerante al troncamento del corpo
    // d'errore al tetto (R-15); un corpo non JSON (es. pagina di un proxy)
    // lascia il messaggio generico.
    final extracted = extractServerError(SyncApiService.bodyText(response));
    final message = extracted.message ?? 'Errore del server';
    final code = extracted.code;
    final retryAfter = SyncApiService.parseRetryAfter(
      response.headers['retry-after'],
    );
    if (response.statusCode == 409 && code == 'offset_mismatch') {
      final serverOffset = _headerInt(response.headers, 'Upload-Offset');
      throw BlobOffsetMismatch(
        serverOffset != null &&
                serverOffset >= 0 &&
                serverOffset <= blobAbsoluteMaxBytes
            ? serverOffset
            : 0,
      );
    }
    throw BlobApiException(
      message,
      response.statusCode,
      code: code,
      retryAfter: retryAfter,
    );
  }

  Map<String, dynamic> _decodeObject(http.Response response) {
    try {
      final decoded = jsonDecode(SyncApiService.bodyText(response));
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {
      // Corpo non JSON (es. pagina HTML di un proxy): si lancia l'errore
      // generico qui sotto.
    }
    throw BlobApiException(
      'Risposta del server non valida',
      response.statusCode,
    );
  }

  // ---- rotte ------------------------------------------------------------

  /// `GET /api/v1/blobs/config`.
  Future<BlobConfig> getConfig({
    required String baseUrl,
    required String token,
  }) async {
    _requireToken(token);
    final uri = Uri.parse('${_cleanUrl(baseUrl)}/api/v1/blobs/config');
    final response = await _send(
      _request('GET', uri, headers: _headers(token)),
      timeout: _smallTimeout,
    );
    if (response.statusCode != 200) _throwFor(response);
    return BlobConfig.fromJson(_decodeObject(response));
  }

  /// `POST /api/v1/blobs/upload`.
  Future<BlobUploadSession> createUpload({
    required String baseUrl,
    required String token,
    required String sha256,
    required int size,
    String? mime,
  }) async {
    _requireToken(token);
    _requireSha256(sha256);
    if (size <= 0) {
      throw BlobApiException(
        'Dimensione del file non valida',
        400,
        code: 'invalid_size',
      );
    }
    if (size > blobAbsoluteMaxBytes) {
      throw BlobApiException('File troppo grande', 413, code: 'file_too_large');
    }
    if (mime != null && !kAttachmentAllowedMimes.contains(mime)) {
      throw BlobApiException(
        'Tipo di file non supportato',
        415,
        code: 'unsupported_media_type',
      );
    }
    final uri = Uri.parse('${_cleanUrl(baseUrl)}/api/v1/blobs/upload');
    final response = await _send(
      _request(
        'POST',
        uri,
        headers: _headers(token, contentType: 'application/json'),
        body: jsonEncode({'sha256': sha256, 'size': size, 'mime': ?mime}),
      ),
      timeout: _smallTimeout,
    );
    if (response.statusCode != 200 && response.statusCode != 201) {
      _throwFor(response);
    }
    final json = _decodeObject(response);
    final status = json['status'];
    if (status == 'exists') {
      return const BlobUploadSession(status: BlobUploadStatus.exists);
    }
    final uploadId = json['upload_id'];
    // Stessa validazione applicata a ogni uso (R-17): un id con spazi o
    // controlli creerebbe una sessione che PATCH/HEAD/DELETE rifiutano
    // sempre, ritentata a ogni pump senza mai ripulirsi. Meglio fallire
    // subito come risposta invalida.
    if (uploadId is! String ||
        uploadId.isEmpty ||
        uploadId.length > 256 ||
        !uploadId.runes.every((r) => r > 0x20 && r != 0x7f)) {
      throw BlobApiException(
        'Risposta del server non valida',
        response.statusCode,
        code: 'invalid_upload_id',
      );
    }
    final offset = json['offset'];
    final chunk = json['chunk_bytes'];
    // Un offset oltre la dimensione dichiarata non è riprendibile: è una
    // risposta incoerente, non un punto da cui continuare a scrivere.
    // Anche un offset frazionario lo è: troncarlo sposterebbe il punto di
    // ripresa di byte mai confermati (R-17).
    if (offset is num &&
        (offset < 0 || offset > size || offset != offset.roundToDouble())) {
      throw BlobApiException(
        'Risposta del server non valida',
        response.statusCode,
      );
    }
    return BlobUploadSession(
      status: status == 'resumed'
          ? BlobUploadStatus.resumed
          : BlobUploadStatus.created,
      uploadId: uploadId,
      offset: offset is num ? offset.toInt() : 0,
      chunkBytes:
          chunk is num &&
              chunk > 0 &&
              chunk == chunk.roundToDouble() &&
              chunk.toInt() > 0
          ? (chunk.toInt() > 16 * 1024 * 1024
                ? 16 * 1024 * 1024
                : chunk.toInt())
          : kAttachmentChunkBytesDefault,
    );
  }

  /// `HEAD /api/v1/blobs/upload?id=…` → offset corrente.
  Future<int> headUpload({
    required String baseUrl,
    required String token,
    required String uploadId,
  }) async {
    _requireToken(token);
    _requireUploadId(uploadId);
    final uri = Uri.parse('${_cleanUrl(baseUrl)}/api/v1/blobs/upload')
        .replace(queryParameters: {'id': uploadId});
    final response = await _send(
      _request('HEAD', uri, headers: _headers(token)),
      timeout: _smallTimeout,
    );
    if (response.statusCode != 200) {
      // HEAD non ha corpo: il codice si deduce dallo status.
      throw BlobApiException(
        'Sessione di upload non disponibile',
        response.statusCode,
        code: response.statusCode == 404 ? 'upload_not_found' : null,
        retryAfter: SyncApiService.parseRetryAfter(
          response.headers['retry-after'],
        ),
      );
    }
    final offset = _headerInt(response.headers, 'Upload-Offset');
    if (offset == null || offset < 0 || offset > blobAbsoluteMaxBytes) {
      throw BlobApiException('Risposta del server non valida', 200);
    }
    return offset;
  }

  /// `PATCH /api/v1/blobs/upload?id=…`: invia un blocco a [offset].
  Future<BlobPatchResult> patchChunk({
    required String baseUrl,
    required String token,
    required String uploadId,
    required int offset,
    required List<int> bytes,
  }) async {
    _requireToken(token);
    _requireUploadId(uploadId);
    // Confronto senza somma: offset vicino a 2^63 traboccherebbe in
    // offset + bytes.length e passerebbe il controllo (R-17).
    if (offset < 0 ||
        bytes.length > blobAbsoluteMaxBytes ||
        offset > blobAbsoluteMaxBytes - bytes.length) {
      throw BlobApiException(
        'Offset di upload non valido',
        400,
        code: 'invalid_offset',
      );
    }
    final uri = Uri.parse('${_cleanUrl(baseUrl)}/api/v1/blobs/upload')
        .replace(queryParameters: {'id': uploadId});
    final request = http.Request('PATCH', uri)
      ..headers.addAll(
        _headers(token, contentType: 'application/offset+octet-stream'),
      )
      ..headers['Upload-Offset'] = '$offset'
      ..bodyBytes = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    // Un'unica scadenza per invio + lettura della risposta (SEC-15), con
    // tetto sul corpo: prima erano due timeout sequenziali da 90 s e un
    // corpo d'errore senza limite.
    final response = await _send(request, timeout: chunkTimeout);
    if (response.statusCode == 204) {
      final next = _headerInt(response.headers, 'Upload-Offset');
      // L'offset deve avanzare e non oltre i byte inviati: un valore
      // indietro, oltre, o FERMO a fronte di byte inviati segnala una
      // risposta incoerente. Accettare next == offset farebbe ri-PATCHare
      // lo stesso blocco in un loop infinito che blocca la coda (R-01).
      if (next != null &&
          (next < offset ||
              next > offset + bytes.length ||
              (bytes.isNotEmpty && next == offset))) {
        throw BlobApiException(
          'Risposta del server non valida',
          204,
          code: 'invalid_response',
        );
      }
      return BlobPatchResult(
        complete: false,
        newOffset: next ?? offset + bytes.length,
      );
    }
    if (response.statusCode == 200) {
      return BlobPatchResult(complete: true, newOffset: offset + bytes.length);
    }
    _throwFor(response);
  }

  /// `DELETE /api/v1/blobs/upload?id=…` (idempotente).
  Future<void> deleteUpload({
    required String baseUrl,
    required String token,
    required String uploadId,
  }) async {
    _requireToken(token);
    _requireUploadId(uploadId);
    final uri = Uri.parse('${_cleanUrl(baseUrl)}/api/v1/blobs/upload')
        .replace(queryParameters: {'id': uploadId});
    final response = await _send(
      _request('DELETE', uri, headers: _headers(token)),
      timeout: _smallTimeout,
    );
    if (response.statusCode != 204 && response.statusCode != 200) {
      _throwFor(response);
    }
  }

  /// `GET /api/v1/blobs/download?sha256=…` con `Range` opzionale. Lo stream
  /// restituito ha timeout di inattività, scadenza totale e tetto assoluto
  /// di byte (SEC-08). Se il server risponde 200 anziché 206 a una
  /// richiesta con `Range`, il chiamante riparte da zero (vedi
  /// [BlobDownload.isPartial]).
  Future<BlobDownload> download({
    required String baseUrl,
    required String token,
    required String sha256,
    int rangeStart = 0,
  }) async {
    _requireToken(token);
    _requireSha256(sha256);
    if (rangeStart < 0 || rangeStart >= _downloadMaxBytes) {
      throw BlobApiException(
        'Intervallo di download non valido',
        400,
        code: 'invalid_range',
      );
    }
    final uri = Uri.parse('${_cleanUrl(baseUrl)}/api/v1/blobs/download')
        .replace(queryParameters: {'sha256': sha256});
    final request = http.Request('GET', uri)
      ..headers.addAll(_headers(token))
      // SEC-01: mai seguire redirect con il Bearer a bordo.
      ..followRedirects = false
      ..maxRedirects = 0;
    if (rangeStart > 0) request.headers['Range'] = 'bytes=$rangeStart-';

    // Attesa degli header con scadenza che, se scatta, annulla il corpo
    // appena arriva invece di lasciarlo accumulare/fluire incustodito.
    final streamed = await _sendForDownload(request);
    final status = streamed.statusCode;
    if (isHttpRedirectStatus(status)) {
      unawaited(streamed.stream.listen(null).cancel());
      throw BlobApiException(
        SyncApiService.redirectRefusedMessage,
        status,
        code: 'redirect_refused',
      );
    }
    if (status != 200 && status != 206) {
      // Corpo d'errore con tetto (SEC-02): _throwFor lancia sempre.
      _throwFor(await _readErrorBody(streamed));
    }
    // Byte ancora consentiti: su 206 il file è già parzialmente presente,
    // su 200 si riparte da zero e vale l'intero tetto.
    final remainingCap = status == 206
        ? _downloadMaxBytes - rangeStart
        : _downloadMaxBytes;
    final declared = streamed.contentLength;
    if (declared != null && (declared < 0 || declared > remainingCap)) {
      unawaited(streamed.stream.listen(null).cancel());
      throw BlobApiException('File troppo grande', 413, code: 'file_too_large');
    }
    if (status == 206) {
      _requireContentRange(streamed, rangeStart, declared);
    }
    return BlobDownload(
      statusCode: status,
      contentLength: declared,
      stream:
          guardedByteStream(
            streamed.stream,
            maxBytes: remainingCap,
            idleTimeout: _downloadIdleTimeout,
            totalTimeout: _downloadTotalTimeout,
            statusCode: status,
          ).handleError((Object e) {
            if (e is HttpBodyTooLargeException) {
              throw BlobApiException(
                'File troppo grande',
                413,
                code: 'file_too_large',
              );
            }
            throw e;
          }),
    );
  }

  Future<http.StreamedResponse> _sendForDownload(http.BaseRequest request) {
    // Stesso schema di guardedSend (R-05): il flag `settled` viene
    // impostato DAL timer, non in un catch dopo il timeout, così non
    // esiste la finestra in cui gli header arrivano "insieme" alla
    // scadenza e il corpo resta a fluire incustodito.
    final completer = Completer<http.StreamedResponse>();
    var settled = false;
    final timer = Timer(_downloadIdleTimeout, () {
      if (settled) return;
      settled = true;
      completer.completeError(
        TimeoutException(
          'Download senza risposta entro $_downloadIdleTimeout',
          _downloadIdleTimeout,
        ),
        StackTrace.current,
      );
    });
    _client
        .send(request)
        .then(
      (streamed) {
        if (settled) {
          // Scadenza già scattata mentre si attendevano gli header: il
          // corpo va annullato appena arriva, nessuno lo sta leggendo.
          unawaited(streamed.stream.listen(null).cancel());
          return;
        }
        settled = true;
        timer.cancel();
        completer.complete(streamed);
      },
      onError: (Object e, StackTrace st) {
        if (settled) return;
        settled = true;
        timer.cancel();
        completer.completeError(e, st);
      },
    );
    return completer.future;
  }

  /// Legge un corpo d'errore con il tetto di [kHttpErrorBodyMaxBytes],
  /// troncando oltre il limite e annullando il resto. Oltre al timeout di
  /// inattività vale una scadenza TOTALE (R-05): un server che gocciola
  /// 1 byte ogni 29 s non deve tenere occupato uno slot di download per
  /// giorni; allo scadere l'errore è [TimeoutException] e la lettura
  /// viene annullata davvero da [guardedByteStream].
  Future<http.Response> _readErrorBody(http.StreamedResponse streamed) async {
    final builder = BytesBuilder(copy: false);
    var received = 0;
    // Il chunk che sfora il tetto viene prima troncato a tetto+1 byte
    // complessivi: così il guard non lo scarta per intero e il prefisso
    // del JSON d'errore resta leggibile (R-15), mentre scadenze e
    // annullamento restano quelli di guardedByteStream.
    var seen = 0;
    final truncated = streamed.stream.map((chunk) {
      if (seen > kHttpErrorBodyMaxBytes) return const <int>[];
      final keep = kHttpErrorBodyMaxBytes + 1 - seen;
      seen += chunk.length;
      return chunk.length <= keep ? chunk : chunk.sublist(0, keep);
    });
    await for (final chunk in guardedByteStream(
      truncated,
      maxBytes: kHttpErrorBodyMaxBytes + 1,
      idleTimeout: _downloadIdleTimeout,
      totalTimeout: _errorBodyTimeout,
      statusCode: streamed.statusCode,
    )) {
      if (received + chunk.length > kHttpErrorBodyMaxBytes) {
        final keep = kHttpErrorBodyMaxBytes - received;
        if (keep > 0) {
          builder.add(
            Uint8List.sublistView(
              chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
              0,
              keep,
            ),
          );
        }
        break; // l'uscita dall'await for annulla la lettura a monte
      }
      received += chunk.length;
      builder.add(chunk);
    }
    return http.Response.bytes(
      builder.takeBytes(),
      streamed.statusCode,
      request: streamed.request,
      headers: streamed.headers,
      isRedirect: streamed.isRedirect,
      persistentConnection: streamed.persistentConnection,
      reasonPhrase: streamed.reasonPhrase,
    );
  }

  /// Su 206 il `Content-Range` deve partire esattamente da [rangeStart]
  /// ed essere coerente con lunghezza dichiarata e tetto assoluto
  /// (SEC-08): altrimenti i byte verrebbero accodati nel punto sbagliato.
  void _requireContentRange(
    http.StreamedResponse streamed,
    int rangeStart,
    int? declared,
  ) {
    final raw = streamed.headers['content-range']?.trim();
    final match = raw == null
        ? null
        : RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(raw);
    final start = match == null ? null : int.tryParse(match.group(1)!);
    final end = match == null ? null : int.tryParse(match.group(2)!);
    final totalRaw = match?.group(3);
    final total = totalRaw == null || totalRaw == '*'
        ? null
        : int.tryParse(totalRaw);
    final valid =
        start == rangeStart &&
        end != null &&
        end >= start! &&
        end < _downloadMaxBytes &&
        (totalRaw == '*' ||
            (total != null && total > end && total <= _downloadMaxBytes)) &&
        (declared == null || declared == end - start + 1);
    if (!valid) {
      unawaited(streamed.stream.listen(null).cancel());
      throw BlobApiException('Risposta del server non valida', 206);
    }
  }
}
