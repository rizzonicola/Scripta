import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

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

/// `GET /api/v1/blobs/config` (contratto §2.2). Parsing tollerante: un campo
/// mancante o non valido ripiega sul default delle costanti.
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

  static int _positiveInt(Object? v, int fallback) =>
      v is num && v > 0 ? v.toInt() : fallback;

  factory BlobConfig.fromJson(Map<String, dynamic> json) {
    final mimes = json['allowed_mime'];
    return BlobConfig(
      enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
      maxFileBytes: _positiveInt(
        json['max_file_bytes'],
        kAttachmentMaxBytesFallback,
      ),
      chunkBytes: _positiveInt(
        json['chunk_bytes'],
        kAttachmentChunkBytesDefault,
      ),
      minChunkBytes: _positiveInt(json['min_chunk_bytes'], 262144),
      maxChunkBytes: _positiveInt(json['max_chunk_bytes'], 16 * 1024 * 1024),
      allowedMime: mimes is List
          ? [for (final m in mimes) if (m is String) m]
          : const [],
      uploadTtlSeconds: _positiveInt(json['upload_ttl_seconds'], 86400),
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
  BlobApiService([http.Client? client])
    : _ownsClient = client == null,
      _client = client ?? http.Client();

  final http.Client _client;
  final bool _ownsClient;
  bool _closed = false;

  /// Timeout dell'intero blocco (deve restare ben sotto i 100 s di un proxy).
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

  static String _cleanUrl(String baseUrl) {
    var url = baseUrl.trim();
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw BlobApiException('URL del server non valido', 400);
    }
    // Stessa regola della sync (`SyncApiService._cleanUrl`): il token non
    // viaggia mai su http in chiaro, salvo verso il loopback.
    final host = uri.host.toLowerCase();
    final loopback = host == 'localhost' || host == '127.0.0.1' || host == '::1';
    if (uri.scheme == 'http' && !loopback) {
      throw BlobApiException('Connessione non sicura non consentita', 400);
    }
    return url;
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

  /// Converte una risposta di errore nell'eccezione tipizzata. Non restituisce
  /// mai: lancia sempre.
  static Never _throwFor(http.Response response) {
    String message = 'Errore del server';
    String? code;
    try {
      final decoded = jsonDecode(SyncApiService.bodyText(response));
      if (decoded is Map<String, dynamic>) {
        final m = decoded['error'];
        final c = decoded['code'];
        if (m is String && m.isNotEmpty) message = m;
        if (c is String && c.isNotEmpty) code = c;
      }
    } catch (_) {
      // Corpo non JSON (es. pagina di un proxy): resta il messaggio generico.
    }
    final retryAfter = SyncApiService.parseRetryAfter(
      response.headers['retry-after'],
    );
    if (response.statusCode == 409 && code == 'offset_mismatch') {
      throw BlobOffsetMismatch(
        _headerInt(response.headers, 'Upload-Offset') ?? 0,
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
      // Vedi sotto.
    }
    throw BlobApiException('Risposta del server non valida', response.statusCode);
  }

  // ---- rotte ------------------------------------------------------------

  /// `GET /api/v1/blobs/config`.
  Future<BlobConfig> getConfig({
    required String baseUrl,
    required String token,
  }) async {
    final uri = Uri.parse('${_cleanUrl(baseUrl)}/api/v1/blobs/config');
    final response = await _client
        .get(uri, headers: _headers(token))
        .timeout(_smallTimeout);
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
    final uri = Uri.parse('${_cleanUrl(baseUrl)}/api/v1/blobs/upload');
    final response = await _client
        .post(
          uri,
          headers: _headers(token, contentType: 'application/json'),
          body: jsonEncode({
            'sha256': sha256,
            'size': size,
            if (mime != null) 'mime': mime,
          }),
        )
        .timeout(_smallTimeout);
    if (response.statusCode != 200 && response.statusCode != 201) {
      _throwFor(response);
    }
    final json = _decodeObject(response);
    final status = json['status'];
    if (status == 'exists') {
      return const BlobUploadSession(status: BlobUploadStatus.exists);
    }
    final uploadId = json['upload_id'];
    if (uploadId is! String || uploadId.isEmpty) {
      throw BlobApiException(
        'Risposta del server non valida',
        response.statusCode,
      );
    }
    final offset = json['offset'];
    final chunk = json['chunk_bytes'];
    return BlobUploadSession(
      status: status == 'resumed'
          ? BlobUploadStatus.resumed
          : BlobUploadStatus.created,
      uploadId: uploadId,
      offset: offset is num && offset >= 0 ? offset.toInt() : 0,
      chunkBytes: chunk is num && chunk > 0
          ? chunk.toInt()
          : kAttachmentChunkBytesDefault,
    );
  }

  /// `HEAD /api/v1/blobs/upload?id=…` → offset corrente.
  Future<int> headUpload({
    required String baseUrl,
    required String token,
    required String uploadId,
  }) async {
    final uri = Uri.parse(
      '${_cleanUrl(baseUrl)}/api/v1/blobs/upload',
    ).replace(queryParameters: {'id': uploadId});
    final response = await _client
        .head(uri, headers: _headers(token))
        .timeout(_smallTimeout);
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
    if (offset == null || offset < 0) {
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
    final uri = Uri.parse(
      '${_cleanUrl(baseUrl)}/api/v1/blobs/upload',
    ).replace(queryParameters: {'id': uploadId});
    final request = http.Request('PATCH', uri)
      ..headers.addAll(
        _headers(token, contentType: 'application/offset+octet-stream'),
      )
      ..headers['Upload-Offset'] = '$offset'
      ..bodyBytes = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final streamed = await _client.send(request).timeout(chunkTimeout);
    final response = await http.Response.fromStream(
      streamed,
    ).timeout(chunkTimeout);
    if (response.statusCode == 204) {
      final next = _headerInt(response.headers, 'Upload-Offset');
      return BlobPatchResult(
        complete: false,
        newOffset: next ?? offset + bytes.length,
      );
    }
    if (response.statusCode == 200) {
      return BlobPatchResult(
        complete: true,
        newOffset: offset + bytes.length,
      );
    }
    _throwFor(response);
  }

  /// `DELETE /api/v1/blobs/upload?id=…` (idempotente).
  Future<void> deleteUpload({
    required String baseUrl,
    required String token,
    required String uploadId,
  }) async {
    final uri = Uri.parse(
      '${_cleanUrl(baseUrl)}/api/v1/blobs/upload',
    ).replace(queryParameters: {'id': uploadId});
    final response = await _client
        .delete(uri, headers: _headers(token))
        .timeout(_smallTimeout);
    if (response.statusCode != 204 && response.statusCode != 200) {
      _throwFor(response);
    }
  }

  /// `GET /api/v1/blobs/download?sha256=…` con `Range` opzionale. Lo stream
  /// restituito ha il timeout "nessun byte per 30 s". Se il server risponde
  /// 200 anziché 206 a una richiesta con `Range`, il chiamante riparte da
  /// zero (vedi [BlobDownload.isPartial]).
  Future<BlobDownload> download({
    required String baseUrl,
    required String token,
    required String sha256,
    int rangeStart = 0,
  }) async {
    final uri = Uri.parse(
      '${_cleanUrl(baseUrl)}/api/v1/blobs/download',
    ).replace(queryParameters: {'sha256': sha256});
    final request = http.Request('GET', uri)..headers.addAll(_headers(token));
    if (rangeStart > 0) request.headers['Range'] = 'bytes=$rangeStart-';
    final streamed = await _client.send(request).timeout(idleTimeout);
    if (streamed.statusCode != 200 && streamed.statusCode != 206) {
      final response = await http.Response.fromStream(streamed);
      _throwFor(response);
    }
    return BlobDownload(
      statusCode: streamed.statusCode,
      contentLength: streamed.contentLength,
      stream: streamed.stream.timeout(idleTimeout),
    );
  }
}
