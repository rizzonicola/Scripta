import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueNotifier, debugPrint;

import '../../../core/database/attachments_dao.dart';
import '../attachment_constants.dart';
import '../models/attachment_auto_download.dart';
import 'attachment_exceptions.dart';
import 'attachment_store.dart';
import 'blob_api_service.dart';

/// Direzione di un trasferimento.
enum TransferDirection { upload, download }

/// Motivo di un errore di trasferimento mostrato dalla UI.
enum TransferError {
  /// Rete assente o instabile: si riprova al prossimo giro.
  network,

  /// `404 blob_not_found`: il file non c'è (più) sul server.
  missingOnServer,

  /// Dimensione o hash non coincidono anche dopo il nuovo tentativo.
  corrupted,

  /// Rifiuto permanente del server (413/415/422).
  rejected,

  /// Spazio sul server esaurito.
  quota,

  /// File locale mancante o altro errore.
  other,
}

/// Avanzamento (o errore) del trasferimento di un singolo allegato.
class TransferProgress {
  final int bytesDone;
  final int bytesTotal;
  final TransferDirection direction;
  final TransferError? error;

  const TransferProgress({
    required this.bytesDone,
    required this.bytesTotal,
    required this.direction,
    this.error,
  });

  double? get fraction =>
      bytesTotal > 0 ? (bytesDone / bytesTotal).clamp(0.0, 1.0) : null;

  // Uguaglianza per valore: lo stato dei provider confronta le mappe di
  // avanzamento e non deve notificare se nulla è cambiato.
  @override
  bool operator ==(Object other) =>
      other is TransferProgress &&
      other.bytesDone == bytesDone &&
      other.bytesTotal == bytesTotal &&
      other.direction == direction &&
      other.error == error;

  @override
  int get hashCode => Object.hash(bytesDone, bytesTotal, direction, error);
}

/// Esegue una richiesta autenticata verso il server (rinnovo token su 401
/// incluso). Fornita dal `SyncNotifier` (`authorizedCall`).
typedef AuthorizedCall =
    Future<T> Function<T>(Future<T> Function(String baseUrl, String token) request);

// Segnali interni di controllo del flusso di upload/download.
abstract class _Signal implements Exception {
  const _Signal();
}

class _RestartSession extends _Signal {
  const _RestartSession();
}

class _PermanentFailure extends _Signal {
  const _PermanentFailure();
}

class _QuotaPause extends _Signal {
  const _QuotaPause();
}

class _GiveUp extends _Signal {
  const _GiveUp(this.error);
  final TransferError error;
}

class _Cancelled extends _Signal {
  const _Cancelled();
}

class _Job {
  _Job(this.generation);
  final int generation;
  bool cancelled = false;
}

/// Orchestra upload e download degli allegati (contratto §7.3 e §7.5).
///
/// NESSUNA tabella di coda: la coda degli upload si ricostruisce da
/// [AttachmentsDao.getPendingUploads] e quella dei download dalla policy di
/// auto-download più le richieste esplicite. Un solo upload alla volta, fino
/// a 2 download in parallelo. [pump] non lancia mai eccezioni e non blocca
/// mai la UI (hash in isolate, lettura a blocchi).
class AttachmentTransferService {
  AttachmentTransferService({
    required this._dao,
    required this._store,
    required this._api,
    required this._authorized,
    required this._canTransfer,
    required this._autoDownloadPolicy,
    this._onChanged,
    this._onUploaded,
    this._onQuotaExceeded,
    Future<void> Function(Duration)? delay,
  }) : _delay = delay ?? Future<void>.delayed;

  final AttachmentsDao _dao;
  final AttachmentStore _store;
  final BlobApiService _api;
  final AuthorizedCall _authorized;
  final bool Function() _canTransfer;
  final AttachmentAutoDownload Function() _autoDownloadPolicy;
  final void Function()? _onChanged;
  final void Function()? _onUploaded;
  final void Function()? _onQuotaExceeded;
  final Future<void> Function(Duration) _delay;

  static const int _maxChunkAttempts = 5;
  static const int _maxRealigns = 3;
  static const int _maxSessionRestarts = 2;
  static const int _maxParallelDownloads = 2;
  static const Duration _quotaPauseDuration = Duration(minutes: 5);
  static const Duration _downloadCooldown = Duration(seconds: 60);

  /// Limite di dimensione per file: quello del server se già noto, altrimenti
  /// il valore di ripiego del contratto.
  int get maxFileBytes => _config?.maxFileBytes ?? kAttachmentMaxBytesFallback;

  /// Stato di avanzamento per id allegato (solo trasferimenti attivi o in
  /// errore). La UI lo legge con `ValueListenableBuilder`/provider.
  final ValueNotifier<Map<String, TransferProgress>> progress =
      ValueNotifier<Map<String, TransferProgress>>(const {});

  bool _disposed = false;
  bool _pumping = false;
  bool _pumpAgain = false;
  int _generation = 0;
  BlobConfig? _config;
  DateTime? _quotaPausedAt;

  final Map<String, _Job> _jobs = {};
  /// Download attivi per hash: due righe possono condividere lo stesso file
  /// (dedupe dello store) e non devono scrivere lo stesso `.part` in parallelo.
  final Set<String> _downloadingShas = {};
  final List<String> _downloadQueue = [];
  /// Falliti in modo DEFINITIVO per la sessione (file mancante sul server,
  /// corrotto, annullato dall'utente): non si riprovano da soli.
  final Set<String> _failedThisSession = {};

  /// Download falliti per rete: si riprovano da soli dopo [_downloadCooldown].
  final Map<String, DateTime> _downloadFailedAt = {};
  final Map<String, DateTime> _lastProgressEmit = {};

  /// Invalida tutti i trasferimenti in corso (cambio account/logout dati):
  /// ogni `await` lungo ricontrolla la generazione prima di scrivere sul DB.
  void invalidate() {
    _generation++;
    _config = null;
    _quotaPausedAt = null;
    _downloadQueue.clear();
    _failedThisSession.clear();
    _downloadFailedAt.clear();
    for (final job in _jobs.values) {
      job.cancelled = true;
    }
    _lastProgressEmit.clear();
    if (!_disposed) progress.value = const {};
  }

  void dispose() {
    _disposed = true;
    for (final job in _jobs.values) {
      job.cancelled = true;
    }
    _jobs.clear();
    progress.dispose();
  }

  // ---- API pubblica ------------------------------------------------------

  /// Avvia (o rilancia) i trasferimenti. Idempotente e rientrante-safe: se un
  /// giro è già in corso ne pianifica uno nuovo alla fine. Non lancia mai.
  Future<void> pump() async {
    if (_disposed) return;
    if (_pumping) {
      _pumpAgain = true;
      return;
    }
    _pumping = true;
    try {
      do {
        _pumpAgain = false;
        await _pumpOnce();
      } while (_pumpAgain && !_disposed);
    } catch (e) {
      debugPrint('AttachmentTransferService.pump: ${e.runtimeType}');
    } finally {
      _pumping = false;
    }
  }

  /// Mette in coda il download di un allegato. Se [userInitiated] (apertura
  /// o "Riprova") ignora la policy di auto-download, passa avanti nella coda
  /// e riprova anche un file già fallito in questa sessione.
  Future<void> enqueueDownload(String id, {bool userInitiated = false}) async {
    if (_disposed) return;
    if (userInitiated && !_canTransfer()) {
      // Nessuna sessione o server senza allegati: l'apertura manuale deve
      // mostrare "nessuna connessione" invece di restare in attesa.
      final row = await _dao.getById(id);
      _emitError(
        id,
        row?.sizeBytes ?? 0,
        TransferDirection.download,
        TransferError.network,
      );
      return;
    }
    if (userInitiated) {
      _failedThisSession.remove(id);
      _downloadFailedAt.remove(id);
      _downloadQueue.remove(id);
      _downloadQueue.insert(0, id);
    } else if (!_downloadQueue.contains(id)) {
      _downloadQueue.add(id);
    }
    await pump();
  }

  /// Ritenta l'upload di una riga rifiutata o in pausa (azione dell'utente).
  Future<void> retryUpload(String id) async {
    _quotaPausedAt = null;
    _failedThisSession.remove(id);
    await _dao.markUploadPending(id);
    _onChanged?.call();
    await pump();
  }

  /// Annulla il trasferimento di [id]: il `.part` resta (il download riprende
  /// da dove era arrivato).
  Future<void> cancel(String id) async {
    _downloadQueue.remove(id);
    final job = _jobs[id];
    if (job != null) job.cancelled = true;
    _failedThisSession.add(id);
    _clearProgress(id);
  }

  // ---- giro principale ----------------------------------------------------

  Future<void> _pumpOnce() async {
    if (!_canTransfer()) return;
    final gen = _generation;
    await Future.wait<void>([_runUploads(gen), _runDownloads(gen)]);
  }

  // ---- upload -------------------------------------------------------------

  Future<void> _runUploads(int gen) async {
    final paused = _quotaPausedAt;
    if (paused != null && DateTime.now().difference(paused) < _quotaPauseDuration) {
      return;
    }
    List<AttachmentRow> pending;
    try {
      pending = await _dao.getPendingUploads();
    } catch (e) {
      debugPrint('AttachmentTransferService: lettura upload falliti (${e.runtimeType})');
      return;
    }
    for (final row in pending) {
      if (_disposed || gen != _generation) return;
      // Nessun salto per i fallimenti transitori: a ogni pump (dopo una sync,
      // "Riprova", nuovo file) un upload in attesa riparte. I rifiuti
      // permanenti diventano `upload_state = 2` e non sono più in coda.
      try {
        await _upload(row, gen);
      } on _QuotaPause {
        _quotaPausedAt = DateTime.now();
        _emitError(row.id, row.sizeBytes, TransferDirection.upload, TransferError.quota);
        _onQuotaExceeded?.call();
        return; // pausa: nessun altro upload ora
      } on _Cancelled {
        _clearProgress(row.id);
      } on _GiveUp catch (e) {
        _emitError(row.id, row.sizeBytes, TransferDirection.upload, e.error);
      } on _PermanentFailure {
        if (gen == _generation) await _dao.markRejected(row.id);
        _emitError(row.id, row.sizeBytes, TransferDirection.upload, TransferError.rejected);
        _onChanged?.call();
      } catch (e) {
        debugPrint('AttachmentTransferService: upload interrotto (${e.runtimeType})');
        _emitError(row.id, row.sizeBytes, TransferDirection.upload, TransferError.network);
      }
    }
  }

  Future<BlobConfig> _getConfig() async {
    final cached = _config;
    if (cached != null) return cached;
    final cfg = await _authorized<BlobConfig>(
      (baseUrl, token) => _api.getConfig(baseUrl: baseUrl, token: token),
    );
    _config = cfg;
    return cfg;
  }

  /// Converte un [BlobApiException] nel segnale di controllo corrispondente
  /// (es. `attachments_disabled`), altrimenti la rilancia.
  Future<T> _guard<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on BlobApiException catch (e) {
      final signal = _signalFor(e);
      if (signal != null) throw signal;
      rethrow;
    }
  }

  int _chunkSizeFor(BlobConfig cfg, int serverSuggested) {
    var size = math.min(serverSuggested, kAttachmentChunkBytesDefault);
    size = math.min(size, cfg.chunkBytes);
    size = math.max(size, cfg.minChunkBytes);
    size = math.min(size, cfg.maxChunkBytes);
    // Contratto §4.3: il client non supera mai 4 MiB, nemmeno se il server
    // suggerisce un minimo più alto.
    size = math.min(size, kAttachmentChunkBytesDefault);
    return size > 0 ? size : kAttachmentChunkBytesDefault;
  }

  Duration _backoff(int attempt, Duration? retryAfter) {
    final ms = math.min(15000, 1500 * math.pow(2, attempt).toInt());
    final base = Duration(milliseconds: ms);
    if (retryAfter == null) return base;
    final capped = retryAfter > const Duration(seconds: 60)
        ? const Duration(seconds: 60)
        : retryAfter;
    return capped > base ? capped : base;
  }

  /// Upload di una riga secondo il contratto §7.3.
  Future<void> _upload(AttachmentRow row, int gen) async {
    final job = _Job(gen);
    _jobs[row.id] = job;
    try {
      if (!isValidSha256(row.sha256)) throw const _PermanentFailure();
      final file = await _store.fileFor(row.sha256);
      if (!await file.exists()) {
        // Nessun file locale da caricare: non recuperabile da qui.
        throw const _PermanentFailure();
      }
      final size = row.sizeBytes;
      final cfg = await _guard(_getConfig);
      if (size > cfg.maxFileBytes) throw const _PermanentFailure();

      _emit(row.id, 0, size, TransferDirection.upload);
      var restarts = 0;
      var done = false;
      while (!done) {
        _check(job);
        final BlobUploadSession session;
        try {
          session = await _authorized<BlobUploadSession>(
            (baseUrl, token) => _api.createUpload(
              baseUrl: baseUrl,
              token: token,
              sha256: row.sha256,
              size: size,
              mime: row.mime,
            ),
          );
        } on BlobApiException catch (e) {
          final signal = _signalFor(e);
          if (signal != null) throw signal;
          rethrow;
        }
        if (session.status == BlobUploadStatus.exists) {
          done = true;
          break;
        }
        final uploadId = session.uploadId;
        if (uploadId == null) throw const _GiveUp(TransferError.other);
        try {
          done = await _sendChunks(
            row: row,
            job: job,
            file: file,
            uploadId: uploadId,
            startOffset: session.offset,
            chunk: _chunkSizeFor(cfg, session.chunkBytes),
          );
        } on _RestartSession {
          restarts++;
          if (restarts > _maxSessionRestarts) {
            throw const _GiveUp(TransferError.network);
          }
        }
      }

      _check(job);
      await _dao.markUploaded(row.id);
      _clearProgress(row.id);
      _onChanged?.call();
      _onUploaded?.call();
    } finally {
      _jobs.remove(row.id);
    }
  }

  /// Converte un errore del server in un segnale di controllo; `null` =
  /// errore transitorio (rete, 5xx, 429...) da ritentare con backoff.
  _Signal? _signalFor(BlobApiException e) {
    final code = e.code;
    final status = e.statusCode;
    if (code == 'quota_exceeded') return const _QuotaPause();
    if (code == 'upload_not_found') return const _RestartSession();
    if (status == 413 || status == 415 || code == 'checksum_mismatch') {
      return const _PermanentFailure();
    }
    if (code == 'attachments_disabled') {
      return const _GiveUp(TransferError.other);
    }
    return null;
  }

  /// Invia i blocchi dal file locale. Ritorna `true` a upload completato.
  /// Ogni giro rilegge il blocco all'offset corrente: dopo un riallineamento
  /// (409 o HEAD) l'offset può essere cambiato.
  Future<bool> _sendChunks({
    required AttachmentRow row,
    required _Job job,
    required File file,
    required String uploadId,
    required int startOffset,
    required int chunk,
  }) async {
    final size = row.sizeBytes;
    var offset = startOffset;
    var realigns = 0;
    var attempt = 0;
    final raf = await file.open();
    try {
      while (true) {
        _check(job);
        if (offset >= size) {
          // Il server dichiara tutto ricevuto ma senza completamento: si
          // ricomincia con una nuova sessione (risponderà `exists`).
          throw const _RestartSession();
        }
        await raf.setPosition(offset);
        final bytes = await raf.read(math.min(chunk, size - offset));
        if (bytes.isEmpty) throw const _PermanentFailure(); // file troncato

        try {
          final sentAt = offset;
          final res = await _authorized<BlobPatchResult>(
            (baseUrl, token) => _api.patchChunk(
              baseUrl: baseUrl,
              token: token,
              uploadId: uploadId,
              offset: sentAt,
              bytes: bytes,
            ),
          );
          if (res.complete) return true;
          offset = res.newOffset;
          realigns = 0;
          attempt = 0;
          _emit(row.id, offset, size, TransferDirection.upload);
        } on BlobOffsetMismatch catch (e) {
          realigns++;
          if (realigns > _maxRealigns) {
            throw const _GiveUp(TransferError.network);
          }
          offset = e.serverOffset;
        } on BlobApiException catch (e) {
          final signal = _signalFor(e);
          if (signal != null) throw signal;
          attempt++;
          if (attempt >= _maxChunkAttempts) {
            throw const _GiveUp(TransferError.network);
          }
          offset = await _realign(uploadId, offset);
          await _delay(_backoff(attempt, e.retryAfter));
        } on _Signal {
          rethrow;
        } catch (_) {
          // Rete/timeout: si riallinea con HEAD e si riprova.
          attempt++;
          if (attempt >= _maxChunkAttempts) {
            throw const _GiveUp(TransferError.network);
          }
          offset = await _realign(uploadId, offset);
          await _delay(_backoff(attempt, null));
        }
      }
    } finally {
      await raf.close();
    }
  }

  /// `HEAD` per riallinearsi dopo un errore. Se la sessione non esiste più
  /// ⇒ [_RestartSession]. Altri errori: si tiene l'offset noto.
  Future<int> _realign(String uploadId, int current) async {
    try {
      return await _authorized<int>(
        (baseUrl, token) =>
            _api.headUpload(baseUrl: baseUrl, token: token, uploadId: uploadId),
      );
    } on BlobApiException catch (e) {
      if (e.code == 'upload_not_found') throw const _RestartSession();
      return current;
    } catch (_) {
      return current;
    }
  }

  // ---- download -----------------------------------------------------------

  Future<void> _runDownloads(int gen) async {
    final ids = await _collectDownloadIds();
    if (ids.isEmpty) return;
    final queue = List<String>.of(ids);
    Future<void> worker() async {
      while (queue.isNotEmpty) {
        if (_disposed || gen != _generation) return;
        final id = queue.removeAt(0);
        _downloadQueue.remove(id);
        try {
          await _downloadOne(id, gen);
        } catch (e) {
          debugPrint('AttachmentTransferService: download interrotto (${e.runtimeType})');
        }
      }
    }

    await Future.wait<void>([
      for (var i = 0; i < _maxParallelDownloads; i++) worker(),
    ]);
  }

  /// Download espliciti (in coda) + candidati dell'auto-download.
  Future<List<String>> _collectDownloadIds() async {
    final result = <String>[];
    final seen = <String>{};
    for (final id in _downloadQueue) {
      if (seen.add(id)) result.add(id);
    }
    final policy = _autoDownloadPolicy();
    if (policy == AttachmentAutoDownload.never) return result;
    try {
      final available = await _store.listAvailableShas();
      final rows = await _dao.getAllActive();
      for (final row in rows) {
        if (_failedThisSession.contains(row.id)) continue;
        if (_isCoolingDown(row.id)) continue;
        if (available.contains(row.sha256)) continue;
        if (!isValidSha256(row.sha256)) continue;
        if (policy == AttachmentAutoDownload.small &&
            row.sizeBytes > kAttachmentAutoDownloadSmallBytes) {
          continue;
        }
        if (seen.add(row.id)) result.add(row.id);
      }
    } catch (e) {
      debugPrint('AttachmentTransferService: candidati download (${e.runtimeType})');
    }
    return result;
  }

  Future<void> _downloadOne(String id, int gen) async {
    if (_jobs.containsKey(id)) return; // già in corso
    final row = await _dao.getById(id);
    if (row == null || row.isDeleted) return;
    if (!isValidSha256(row.sha256)) return;
    if (await _store.exists(row.sha256)) {
      _clearProgress(id);
      return;
    }
    // Stesso file già in download per un'altra riga: si attende quel
    // trasferimento (lo stato "disponibile" è per hash, non per riga).
    if (!_downloadingShas.add(row.sha256)) return;
    final job = _Job(gen);
    _jobs[id] = job;
    try {
      await _downloadWithRetry(row, job);
      _clearProgress(id);
      _onChanged?.call();
    } on _Cancelled {
      _clearProgress(id);
    } on _GiveUp catch (e) {
      _failedThisSession.add(id);
      _emitError(id, row.sizeBytes, TransferDirection.download, e.error);
      _onChanged?.call();
    } on BlobApiException catch (e) {
      final missing = e.code == 'blob_not_found';
      if (missing) {
        _failedThisSession.add(id);
      } else {
        _downloadFailedAt[id] = DateTime.now();
      }
      _emitError(
        id,
        row.sizeBytes,
        TransferDirection.download,
        missing ? TransferError.missingOnServer : TransferError.network,
      );
      _onChanged?.call();
    } catch (e) {
      debugPrint('AttachmentTransferService: download fallito (${e.runtimeType})');
      _downloadFailedAt[id] = DateTime.now();
      _emitError(id, row.sizeBytes, TransferDirection.download, TransferError.network);
      _onChanged?.call();
    } finally {
      _downloadingShas.remove(row.sha256);
      _jobs.remove(id);
    }
  }

  /// Contratto §7.5: `.part`, `Range`, verifica lunghezza + hash, rename
  /// atomico. Un solo nuovo tentativo su mismatch, poi "corrotto".
  Future<void> _downloadWithRetry(AttachmentRow row, _Job job) async {
    final sha = row.sha256;
    final size = row.sizeBytes;
    for (var attempt = 0; attempt < 2; attempt++) {
      _check(job);
      final part = await _store.partFor(sha);
      await part.parent.create(recursive: true);

      var start = await part.exists() ? await part.length() : 0;
      if (start > size) {
        await part.delete();
        start = 0;
      }

      if (start < size) {
        final download = await _authorized<BlobDownload>(
          (baseUrl, token) => _api.download(
            baseUrl: baseUrl,
            token: token,
            sha256: sha,
            rangeStart: start,
          ),
        );
        // 200 al posto di 206: il server ignora Range, si riparte da zero.
        final resume = start > 0 && download.isPartial;
        var written = resume ? start : 0;
        final sink = part.openWrite(
          mode: resume ? FileMode.append : FileMode.write,
        );
        try {
          _emit(row.id, written, size, TransferDirection.download);
          await for (final chunk in download.stream) {
            _check(job);
            written += chunk.length;
            // Un server ostile può ignorare `size_bytes` e continuare a
            // inviare byte: fermarsi prima di riempire il disco.
            if (written > size) {
              try {
                await sink.close();
              } catch (_) {}
              try {
                await part.delete();
              } catch (_) {}
              throw const _GiveUp(TransferError.corrupted);
            }
            sink.add(chunk);
            _emit(row.id, written, size, TransferDirection.download);
          }
          await sink.flush();
          await sink.close();
        } catch (_) {
          try {
            await sink.close();
          } catch (_) {
            // Già chiuso.
          }
          rethrow; // il .part resta per riprendere
        }
      }

      try {
        await _store.verifyAndPromotePart(sha, size);
        return;
      } on AttachmentCorruptedException {
        // verifyAndPromotePart ha già eliminato il .part.
        if (attempt == 1) throw const _GiveUp(TransferError.corrupted);
      }
    }
  }

  // ---- utilità -------------------------------------------------------------

  bool _isCoolingDown(String id) {
    final at = _downloadFailedAt[id];
    if (at == null) return false;
    if (DateTime.now().difference(at) >= _downloadCooldown) {
      _downloadFailedAt.remove(id);
      return false;
    }
    return true;
  }

  void _check(_Job job) {
    if (_disposed || job.cancelled || job.generation != _generation) {
      throw const _Cancelled();
    }
  }

  void _emit(String id, int done, int total, TransferDirection dir) {
    if (_disposed) return;
    final now = DateTime.now();
    final last = _lastProgressEmit[id];
    final isFinal = total > 0 && done >= total;
    if (!isFinal &&
        last != null &&
        now.difference(last) < const Duration(milliseconds: 120)) {
      return;
    }
    _lastProgressEmit[id] = now;
    progress.value = {
      ...progress.value,
      id: TransferProgress(bytesDone: done, bytesTotal: total, direction: dir),
    };
  }

  void _emitError(
    String id,
    int total,
    TransferDirection dir,
    TransferError error,
  ) {
    if (_disposed) return;
    progress.value = {
      ...progress.value,
      id: TransferProgress(
        bytesDone: 0,
        bytesTotal: total,
        direction: dir,
        error: error,
      ),
    };
  }

  void _clearProgress(String id) {
    _lastProgressEmit.remove(id);
    if (_disposed || !progress.value.containsKey(id)) return;
    final next = Map<String, TransferProgress>.of(progress.value)..remove(id);
    progress.value = next;
  }
}
