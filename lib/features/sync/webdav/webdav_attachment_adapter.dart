import 'dart:async';
import 'dart:typed_data' show Uint8List;

import 'package:crypto/crypto.dart' show Digest, sha256;

import '../../../core/database/attachments_dao.dart';
import '../../../features/attachments/services/attachment_exceptions.dart';
import '../../../features/attachments/services/attachment_store.dart';
import 'webdav_client.dart';
import 'webdav_errors.dart';
import 'webdav_manifest.dart';
import 'webdav_mapping.dart';

/// Adattatore blob WebDAV sopra lo store allegati esistente (design §3):
/// streaming in entrambe le direzioni, mai il file intero in RAM.
///
/// - Upload: `putStreamAtomically` dal file dello store con
///   Content-Length noto (niente chunked).
/// - Download: stream del client dentro `AttachmentStore.ingestStream`,
///   che conta i byte, sniffa il MIME, calcola lo sha256 e promuove con
///   rename atomico (dedupe per hash). L'hash risultante DEVE coincidere
///   con quello atteso: altrimenti il blob scaricato non viene usato
///   (resta nello store indirizzato dal suo vero hash, innocuo) e il
///   chiamante riceve un errore tipizzato.
/// - Verifica esterna: stream hashato e ingerito nello store, così i
///   byte di un blob modificato fuori dall'app sono già preservati se
///   devono diventare una copia di conflitto.
class WebDavAttachmentAdapter {
  WebDavAttachmentAdapter({required this.client, required this.store});

  /// Lock per-id condiviso tra istanze (runner parallelo, pump,
  /// download manuale, verifica esterna): lo stesso allegato sulla
  /// stessa identità non viene mai trasferito due volte in
  /// contemporanea, in nessuna direzione e A PRESCINDERE dallo sha
  /// (upload del vecchio contenuto e download/verify del nuovo sullo
  /// stesso id si serializzano: la pump non deve scaricare un blob
  /// mentre lo sta caricando). Solo stessa direzione E stesso sha (o
  /// stesso path per la verifica) condividono l'esito; altrimenti si
  /// attende e poi si esegue il proprio trasferimento.
  ///
  /// Chi si aggancia a un upload condiviso NON salta il proprio
  /// beforeMove: tutti i callback registrati prima della fase MOVE
  /// vengono eseguiti dal proprietario del volo subito prima del
  /// MOVE (guardia destinazione del runner e ricontrollo riga della
  /// pump valgono entrambi, chiunque abbia iniziato). Se un callback
  /// lancia, il MOVE non atterra: quel chiamante riceve la propria
  /// eccezione, gli altri un 412 tipizzato — mai l'eccezione privata
  /// di un altro chiamante. Chi arriva a callback già eseguiti (MOVE
  /// in corso) si serializza ed esegue il proprio trasferimento.
  static final Map<String, _Flight> _inFlight = {};

  /// Hash verificati memoizzati per path+size+mtime: la verifica
  /// pre-upload non ri-hasha un blob immutato a ogni giro.
  static final Map<String, String> _verifiedHashes = {};

  Future<T> _singleFlight<T>(
    String key,
    String shareKey,
    Future<T> Function(Future<void> Function() beforeMove) action, {
    Future<void> Function()? beforeMove,
  }) {
    final existing = _inFlight[key];
    if (existing != null &&
        existing.shareKey == shareKey &&
        !existing.callbacksStarted) {
      final waiter = _Waiter(beforeMove);
      existing.waiters.add(waiter);
      return _deliver<T>(existing, waiter);
    }
    final flight = _Flight(shareKey);
    final waiter = _Waiter(beforeMove);
    flight.waiters.add(waiter);
    Future<void> combinedBeforeMove() async {
      // Da qui in poi nessun nuovo aggancio: chi arriva si serializza.
      flight.callbacksStarted = true;
      var failed = false;
      for (final w in List.of(flight.waiters)) {
        try {
          await w.beforeMove?.call();
        } catch (e, st) {
          w.error = e;
          w.stackTrace = st;
          failed = true;
        }
      }
      if (failed) throw const _CallbackFailure();
    }

    final Future<T> future;
    if (existing == null) {
      future = action(combinedBeforeMove);
    } else {
      // Stesso id, altro sha/direzione (o MOVE già in corso):
      // serializza, poi esegui il proprio trasferimento.
      future = existing.future.then(
        (_) => action(combinedBeforeMove),
        onError: (_) => action(combinedBeforeMove),
      );
    }
    flight.future = future;
    _inFlight[key] = flight;
    unawaited(
      future.then(
        (_) {
          if (identical(_inFlight[key], flight)) _inFlight.remove(key);
        },
        onError: (_) {
          if (identical(_inFlight[key], flight)) _inFlight.remove(key);
        },
      ),
    );
    return _deliver<T>(flight, waiter);
  }

  /// Esito per il singolo chiamante di un volo (condiviso o no): la
  /// propria eccezione beforeMove se è la sua a essere fallita, un
  /// 412 tipizzato se è fallita quella di un altro, altrimenti
  /// l'errore del trasferimento normalizzato a [WebDavException]
  /// (il blocco http-nome resta [WebDavConnectException] tipizzato).
  Future<T> _deliver<T>(_Flight flight, _Waiter waiter) async {
    try {
      return await flight.future as T;
    } catch (e) {
      final own = waiter.error;
      if (own != null) {
        Error.throwWithStackTrace(own, waiter.stackTrace ?? StackTrace.current);
      }
      if (e is _CallbackFailure) {
        throw const WebDavException(
          WebDavErrorKind.preconditionFailed,
          statusCode: 412,
          retryable: true,
        );
      }
      if (e is WebDavException) rethrow;
      // Blocco http-nome riattivato a metà trasferimento: errore
      // tipizzato del gate, non un localError generico — il runner
      // deve abortire il giro, non trattarlo da pending per-file.
      if (e is WebDavConnectException) rethrow;
      throw const WebDavException(WebDavErrorKind.localError);
    }
  }

  String _blobKey(String attachmentId) =>
      'blob|${client.identityKey}|$attachmentId';

  final WebDavClient client;
  final AttachmentStore store;

  /// Path remoto per la riga, o errore di configurazione se id/mime non
  /// sono ammessi (mai costruire percorsi da dati non validati).
  List<String> segmentsFor(AttachmentRow row) {
    final path = attachmentRemotePath(row.id, row.mime);
    if (path == null) {
      throw const WebDavException(WebDavErrorKind.validation);
    }
    return pathSegments(path);
  }

  List<String> segmentsForPath(String path) => pathSegments(path);

  /// True se i byte locali ci sono e hanno la dimensione dichiarata.
  /// L'hash completo non si ricalcola a ogni giro (costo): lo hanno
  /// verificato ingest/promozione, e l'upload dichiara Content-Length.
  Future<bool> hasLocalBlob(AttachmentRow row) async {
    if (!isValidSha256(row.sha256)) return false;
    // Solo length: restituisce null per blob assente o symlink
    // (stessi controlli di exists), quindi exists+length pagava due
    // volte link-check e stat per allegato a ogni giro.
    return await store.length(row.sha256) == row.sizeBytes;
  }

  /// Carica il blob della riga in streaming atomico. Restituisce l'ETag
  /// di risposta se il server lo fornisce.
  Future<String?> upload(
    AttachmentRow row, {
    void Function(int bytesDone, int bytesTotal)? onProgress,

    /// Ultima verifica prima del MOVE (dopo l'hash tee): identità
    /// ancora corrente, destinazione invariata dal piano, riga non
    /// sostituita. Se lancia, il MOVE non atterra e il temp viene
    /// rimosso dal client.
    Future<void> Function()? beforeMove,
  }) {
    final segments = segmentsFor(row);
    return _singleFlight(
      _blobKey(row.id),
      'up|${row.sha256}',
      (combined) => _uploadVerified(
        row,
        segments,
        onProgress: onProgress,
        beforeMove: combined,
      ),
      beforeMove: beforeMove,
    );
  }

  Future<String?> _uploadVerified(
    AttachmentRow row,
    List<String> segments, {
    void Function(int bytesDone, int bytesTotal)? onProgress,
    Future<void> Function()? beforeMove,
  }) async {
    final file = await store.fileFor(row.sha256);
    if (!await store.exists(row.sha256)) {
      throw const WebDavException(WebDavErrorKind.localError);
    }
    final length = await file.length();
    if (length != row.sizeBytes || !isValidSha256(row.sha256)) {
      throw const WebDavException(WebDavErrorKind.localError);
    }
    // Hash del blob locale verificato PRIMA dell'upload: dimensione
    // giusta non basta, byte corrotti/sostituiti non devono partire
    // sotto lo sha256 dichiarato nel manifest.
    final stat = await file.stat();
    final memoKey =
        '${file.path}|$length|${stat.modified.microsecondsSinceEpoch}';
    var actualHash = _verifiedHashes[memoKey];
    if (actualHash == null) {
      final digestSink = _DigestSink();
      final input = sha256.startChunkedConversion(digestSink);
      await for (final chunk in file.openRead()) {
        input.add(chunk);
      }
      input.close();
      actualHash = digestSink.digest.toString();
      if (_verifiedHashes.length >= 128) _verifiedHashes.clear();
      _verifiedHashes[memoKey] = actualHash;
    }
    if (actualHash != row.sha256) {
      throw const WebDavException(WebDavErrorKind.localError);
    }
    // Tee: l'hash si ricalcola sui byte EFFETTIVAMENTE inviati. Il
    // pre-hash sopra non basta (il file potrebbe cambiare tra verifica
    // e stream, stessa dimensione): se il digest dello stream non
    // coincide, si abortisce prima del MOVE e il temp viene rimosso,
    // mai un blob corrotto sotto lo sha256 dichiarato.
    var sent = 0;
    final digestSink = _DigestSink();
    final hashInput = sha256.startChunkedConversion(digestSink);
    final stream = file.openRead().map((chunk) {
      sent += chunk.length;
      hashInput.add(chunk);
      onProgress?.call(sent, length);
      return chunk;
    });
    return client.putStreamAtomically(
      segments,
      stream,
      contentLength: length,
      contentType: row.mime,
      beforeMove: () async {
        hashInput.close();
        if (sent != length || digestSink.digest.toString() != row.sha256) {
          throw const WebDavException(WebDavErrorKind.localError);
        }
        await beforeMove?.call();
      },
    );
  }

  /// Scarica il blob remoto di [row] nello store verificando hash e
  /// dimensione. [remotePath] è il path visto nel PROPFIND/manifest
  /// (l'estensione può differire da quella canonica per file esterni).
  Future<void> download(
    AttachmentRow row, {
    String? remotePath,
    void Function(int bytesDone, int bytesTotal)? onProgress,
  }) {
    final segments = remotePath != null
        ? segmentsForPath(remotePath)
        : segmentsFor(row);
    return _singleFlight(
      _blobKey(row.id),
      'down|${row.sha256}|${remotePath ?? ''}',
      (_) => _downloadVerified(row, segments, onProgress: onProgress),
    );
  }

  Future<void> _downloadVerified(
    AttachmentRow row,
    List<String> segments, {
    void Function(int bytesDone, int bytesTotal)? onProgress,
  }) async {
    final ext = webDavAttachmentExtension(row.mime);
    if (ext == null || !isValidSha256(row.sha256)) {
      throw const WebDavException(WebDavErrorKind.validation);
    }
    final download = await client.download(segments, maxBytes: row.sizeBytes);
    if (download.notModified) {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    }
    final IngestResult result;
    try {
      result = await store.ingestStream(
        source: download.stream,
        fileName: 'blob.$ext',
        maxBytes: row.sizeBytes,
        onProgress: onProgress == null
            ? null
            : (bytes) => onProgress(bytes, row.sizeBytes),
      );
    } on AttachmentTooLargeException {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    } on AttachmentUnsupportedException {
      throw const WebDavException(WebDavErrorKind.validation);
    }
    if (result.sha256 != row.sha256 || result.sizeBytes != row.sizeBytes) {
      // Byte diversi dal manifest: mai applicare, mai fingere successo.
      throw const WebDavException(WebDavErrorKind.checksumMismatch);
    }
    if (result.mime != row.mime) {
      throw const WebDavException(WebDavErrorKind.validation);
    }
  }

  /// Pre-pass verifica esterna: scarica in streaming, ingerisce nello
  /// store (preservazione) e restituisce hash+dimensione reali e il
  /// MIME sniffato dai byte (null = non riconosciuto).
  /// Un contenuto non riconosciuto come PDF/immagine, o di tipo
  /// diverso da quello atteso, viene comunque hashato in streaming
  /// senza conservarlo: l'hash serve al planner, i byte incoerenti
  /// non entrano nello store e il chiamante blocca l'entità invece
  /// di adottare l'hash.
  /// [etag] è quello del GET di verifica: il chiamante lo fissa come
  /// fingerprint dei byte verificati, così una mutazione successiva
  /// alla verifica non viene adottata come pianificata.
  Future<
    ({String sha256, int sizeBytes, bool stored, String? mime, String? etag})
  >
  verifyExternal(
    String remotePath, {
    required String attachmentId,
    required String mime,
  }) {
    // Nel lock per-id come upload/download: la verifica non deve
    // leggere il blob mentre la pump lo sta sostituendo (o viceversa).
    return _singleFlight(
      _blobKey(attachmentId),
      'verify|$remotePath|$mime',
      (_) => _verifyExternal(remotePath, mime: mime),
    );
  }

  Future<
    ({String sha256, int sizeBytes, bool stored, String? mime, String? etag})
  >
  _verifyExternal(String remotePath, {required String mime}) async {
    final ext = webDavAttachmentExtension(mime);
    final download = await client.download(
      segmentsForPath(remotePath),
      maxBytes: kWebDavAttachmentMaxBytes,
    );
    if (ext == null) {
      final hashed = await _hashStream(download.stream);
      return (
        sha256: hashed.sha256,
        sizeBytes: hashed.sizeBytes,
        stored: false,
        mime: sniffMime(hashed.head),
        etag: download.etag,
      );
    }
    // Tee: ingest consuma lo stream; se il contenuto non è un tipo
    // ammesso ingest lancia dopo aver letto tutto, e l'hash calcolato
    // in parallelo resta disponibile per la ri-pianificazione.
    var size = 0;
    final head = <int>[];
    final digestSink = _DigestSink();
    final hashInput = sha256.startChunkedConversion(digestSink);
    final tee = download.stream.map((chunk) {
      size += chunk.length;
      hashInput.add(chunk);
      if (head.length < 1024) {
        head.addAll(chunk.take(1024 - head.length));
      }
      return chunk;
    });
    try {
      final result = await store.ingestStream(
        source: tee,
        fileName: 'blob.$ext',
        maxBytes: kAttachmentAbsoluteMaxBytes,
      );
      hashInput.close();
      return (
        sha256: result.sha256,
        sizeBytes: result.sizeBytes,
        stored: true,
        mime: result.mime,
        etag: download.etag,
      );
    } on AttachmentUnsupportedException {
      hashInput.close();
      return (
        sha256: digestSink.digest.toString(),
        sizeBytes: size,
        stored: false,
        mime: sniffMime(Uint8List.fromList(head)),
        etag: download.etag,
      );
    } on AttachmentTooLargeException {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    }
  }

  Future<({String sha256, int sizeBytes, Uint8List head})> _hashStream(
    Stream<List<int>> stream,
  ) async {
    var size = 0;
    final head = <int>[];
    final digestSink = _DigestSink();
    final input = sha256.startChunkedConversion(digestSink);
    await for (final chunk in stream) {
      size += chunk.length;
      input.add(chunk);
      if (head.length < 1024) {
        head.addAll(chunk.take(1024 - head.length));
      }
    }
    input.close();
    return (
      sha256: digestSink.digest.toString(),
      sizeBytes: size,
      head: Uint8List.fromList(head),
    );
  }
}

/// Volo single-flight per id: esito condiviso, callback beforeMove
/// di tutti i chiamanti agganciati prima della fase MOVE.
class _Flight {
  _Flight(this.shareKey);

  final String shareKey;
  late final Future<dynamic> future;
  final List<_Waiter> waiters = [];
  bool callbacksStarted = false;
}

class _Waiter {
  _Waiter(this.beforeMove);

  final Future<void> Function()? beforeMove;
  Object? error;
  StackTrace? stackTrace;
}

/// Almeno un beforeMove del volo ha lanciato: il MOVE non è
/// atterrato. Tradotto per ciascun chiamante da `_deliver`.
class _CallbackFailure implements Exception {
  const _CallbackFailure();
}

class _DigestSink implements Sink<Digest> {
  late Digest digest;

  @override
  void add(Digest data) => digest = data;

  @override
  void close() {}
}
