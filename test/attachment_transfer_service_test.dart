import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/features/attachments/models/attachment_auto_download.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/attachments/services/attachment_transfer_service.dart';
import 'package:scripta/features/attachments/services/blob_api_service.dart';

Uint8List _pdf(int extra) => Uint8List.fromList([
  ...'%PDF-1.4\n'.codeUnits,
  ...List<int>.generate(extra, (i) => 0x20 + (i % 90)),
  ...'%%EOF'.codeUnits,
]);

String _sha(List<int> b) => sha256.convert(b).toString();

/// API finta: tiene in memoria una sessione di upload e i blob.
class _FakeApi extends BlobApiService {
  _FakeApi() : chunk = 100;
  final int chunk;
  final Map<String, List<int>> blobs = {};
  final List<int> received = [];
  String? expectedSha;
  int? expectedSize;
  int patchCalls = 0;
  int failNextPatches = 0;
  int headCalls = 0;
  int failPatchAfterAccept = -1;
  bool _failedAfterAccept = false;
  final List<int> patchOffsets = [];
  Completer<void>? patchEntered;
  Completer<void>? patchGate;
  bool existsAlready = false;
  Object? createError;
  Object? patchError;
  bool corruptDownloads = false;
  int downloadCalls = 0;
  Duration downloadDelay = Duration.zero;
  final List<int> rangeStarts = [];
  final List<int> patchSizes = [];
  int extraDownloadBytes = 0;
  BlobConfig? config;
  int createdChunkBytes = 100;

  @override
  Future<BlobConfig> getConfig({required String baseUrl, required String token}) async =>
      config ?? BlobConfig(chunkBytes: chunk, minChunkBytes: 10, maxChunkBytes: 1000);

  @override
  Future<BlobUploadSession> createUpload({
    required String baseUrl,
    required String token,
    required String sha256,
    required int size,
    String? mime,
  }) async {
    if (createError != null) throw createError!;
    if (existsAlready) return const BlobUploadSession(status: BlobUploadStatus.exists);
    expectedSha = sha256;
    expectedSize = size;
    return BlobUploadSession(
      status: received.isEmpty ? BlobUploadStatus.created : BlobUploadStatus.resumed,
      uploadId: 'up1',
      offset: received.length,
      chunkBytes: createdChunkBytes,
    );
  }

  @override
  Future<int> headUpload({required String baseUrl, required String token, required String uploadId}) async {
    headCalls++;
    return received.length;
  }

  @override
  Future<BlobPatchResult> patchChunk({
    required String baseUrl,
    required String token,
    required String uploadId,
    required int offset,
    required List<int> bytes,
  }) async {
    patchCalls++;
    patchOffsets.add(offset);
    patchSizes.add(bytes.length);
    patchEntered?.complete();
    await patchGate?.future;
    if (patchError != null) throw patchError!;
    if (failNextPatches > 0) {
      failNextPatches--;
      throw const SocketException('rete caduta');
    }
    if (offset != received.length) throw BlobOffsetMismatch(received.length);
    received.addAll(bytes);
    if (!_failedAfterAccept &&
        failPatchAfterAccept >= 0 &&
        received.length >= failPatchAfterAccept) {
      _failedAfterAccept = true;
      throw const SocketException('rete caduta dopo l\'accettazione');
    }
    if (received.length >= expectedSize!) {
      blobs[expectedSha!] = List<int>.of(received);
      return BlobPatchResult(complete: true, newOffset: received.length);
    }
    return BlobPatchResult(complete: false, newOffset: received.length);
  }

  @override
  Future<BlobDownload> download({
    required String baseUrl,
    required String token,
    required String sha256,
    int rangeStart = 0,
  }) async {
    downloadCalls++;
    rangeStarts.add(rangeStart);
    if (downloadDelay > Duration.zero) await Future<void>.delayed(downloadDelay);
    final data = blobs[sha256];
    if (data == null) throw BlobApiException('x', 404, code: 'blob_not_found');
    var slice = data.sublist(rangeStart);
    if (extraDownloadBytes > 0) {
      slice = [...slice, ...List<int>.filled(extraDownloadBytes, 0x41)];
    }
    if (corruptDownloads) {
      slice = List<int>.of(slice);
      slice[slice.length ~/ 2] ^= 0xFF;
    }
    return BlobDownload(
      statusCode: rangeStart > 0 ? 206 : 200,
      contentLength: slice.length,
      stream: Stream.fromIterable([
        for (var i = 0; i < slice.length; i += 50)
          slice.sublist(i, i + 50 > slice.length ? slice.length : i + 50),
      ]),
    );
  }
}

AttachmentRow _row(String id, Uint8List bytes, {int uploadState = 1}) => AttachmentRow(
  id: id,
  name: '$id.pdf',
  folderId: null,
  kind: 'pdf',
  mime: 'application/pdf',
  sizeBytes: bytes.length,
  sha256: _sha(bytes),
  isFavorite: false,
  isPinned: false,
  createdAt: 1,
  updatedAt: 1,
  deletedAt: null,
  uploadState: uploadState,
);

void main() {
  late Directory tmp;
  late AttachmentStore store;
  late AttachmentsDao dao;
  late _FakeApi api;
  late AttachmentTransferService svc;
  var uploaded = 0;
  var quota = 0;

  AttachmentTransferService build({
    AttachmentAutoDownload policy = AttachmentAutoDownload.never,
  }) => AttachmentTransferService(
    dao: dao,
    store: store,
    api: api,
    authorized: <T>(request) => request('https://notes.example.com', 'tok'),
    canTransfer: () => true,
    autoDownloadPolicy: () => policy,
    onUploaded: () => uploaded++,
    onQuotaExceeded: () => quota++,
    delay: (_) async {}, // nessuna attesa reale nei test
  );

  setUp(() async {
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    tmp = await Directory.systemTemp.createTemp('scripta_transfer_');
    AppDatabase.debugDatabasePathOverride = p.join(tmp.path, 'db.sqlite');
    store = AttachmentStore(rootProvider: () async => Directory(p.join(tmp.path, 'att')));
    dao = AttachmentsDao();
    api = _FakeApi();
    uploaded = 0;
    quota = 0;
    svc = build();
  });

  tearDown(() async {
    svc.dispose();
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<AttachmentRow> addLocal(String id, Uint8List bytes, {int state = 1}) async {
    final f = await store.fileFor(_sha(bytes));
    await f.parent.create(recursive: true);
    await f.writeAsBytes(bytes);
    final row = _row(id, bytes, uploadState: state);
    await dao.insert(row);
    return row;
  }

  test('upload a blocchi: completa e passa a upload_state = 0', () async {
    final bytes = _pdf(450);
    await addLocal('a', bytes);
    await svc.pump();
    expect(api.blobs[_sha(bytes)], bytes);
    expect(api.patchCalls, greaterThan(1));
    expect((await dao.getById('a'))!.uploadState, 0);
    expect(uploaded, 1);
    expect((await dao.getDirtyForPush()).map((r) => r.id), ['a']);
  });

  test('il blocco non supera mai 4 MiB anche con min_chunk_bytes alto', () async {
    api.config = const BlobConfig(
      chunkBytes: 4 * 1024 * 1024,
      minChunkBytes: 8 * 1024 * 1024,
      maxChunkBytes: 16 * 1024 * 1024,
    );
    api.createdChunkBytes = 8 * 1024 * 1024;
    final bytes = _pdf(5 * 1024 * 1024);
    await addLocal('a', bytes);
    await svc.pump();
    expect(api.patchSizes, isNotEmpty);
    expect(api.patchSizes.every((n) => n <= 4 * 1024 * 1024), isTrue);
  });

  test('interruzione a metà: HEAD e ripresa dall\'offset accettato', () async {
    final bytes = _pdf(450);
    await addLocal('a', bytes);
    api.failPatchAfterAccept = 150;
    await svc.pump();
    expect(api.blobs[_sha(bytes)], bytes);
    expect(api.headCalls, greaterThan(0));
    expect(api.patchOffsets.where((o) => o == 0).length, 1);
    expect(api.patchOffsets, contains(200));
    expect((await dao.getById('a'))!.uploadState, 0);
  });

  test('troppi errori consecutivi: resta pending e il pump successivo riprova', () async {
    final bytes = _pdf(450);
    await addLocal('a', bytes);
    api.failNextPatches = 100;
    await svc.pump();
    expect((await dao.getById('a'))!.uploadState, 1);
    expect(svc.progress.value['a']?.error, TransferError.network);

    // Rete tornata: lo STESSO servizio (stessa sessione) deve ritentare da solo
    // al pump successivo (es. dopo una sync), senza riavvio dell'app.
    api.failNextPatches = 0;
    await svc.pump();
    expect((await dao.getById('a'))!.uploadState, 0);
    expect(api.blobs[_sha(bytes)], bytes);
    expect(svc.progress.value.containsKey('a'), isFalse);
  });

  test('download fallito per rete: "Riprova" dell\'utente scarica subito', () async {
    final bytes = _pdf(300);
    await dao.applyRemoteLWWBatch([_row('d', bytes, uploadState: 0)]);
    // Il blob non c'è ancora sul fake: 404 => "mancante"; poi compare.
    await svc.enqueueDownload('d', userInitiated: true);
    expect(svc.progress.value['d']?.error, TransferError.missingOnServer);
    api.blobs[_sha(bytes)] = bytes;
    await svc.enqueueDownload('d', userInitiated: true);
    expect(await store.exists(_sha(bytes)), isTrue);
    expect(svc.progress.value.containsKey('d'), isFalse);
  });

  test('due righe con lo stesso sha: un solo download, file integro', () async {
    final bytes = _pdf(400);
    await dao.applyRemoteLWWBatch([
      _row('d1', bytes, uploadState: 0),
      _row('d2', bytes, uploadState: 0),
    ]);
    api.blobs[_sha(bytes)] = bytes;
    api.downloadDelay = const Duration(milliseconds: 50);
    final s = build(policy: AttachmentAutoDownload.always);
    addTearDown(s.dispose);
    await s.pump();
    expect(api.downloadCalls, 1);
    expect(await store.exists(_sha(bytes)), isTrue);
  });

  test('blob già presente sul server (exists): nessun PATCH', () async {
    await addLocal('a', _pdf(100));
    api.existsAlready = true;
    await svc.pump();
    expect(api.patchCalls, 0);
    expect((await dao.getById('a'))!.uploadState, 0);
  });

  test('413: upload_state = 2 (rifiutato)', () async {
    await addLocal('a', _pdf(100));
    api.patchError = BlobApiException('big', 413, code: 'chunk_too_large');
    await svc.pump();
    expect((await dao.getById('a'))!.uploadState, 2);
    expect(svc.progress.value['a']?.error, TransferError.rejected);
  });

  test('quota esaurita: callback, nessuna modifica di stato', () async {
    await addLocal('a', _pdf(100));
    api.createError = BlobApiException('q', 409, code: 'quota_exceeded');
    await svc.pump();
    expect(quota, 1);
    expect((await dao.getById('a'))!.uploadState, 1);
  });

  test('download con hash corretto: file promosso nello store', () async {
    final bytes = _pdf(300);
    final row = _row('d', bytes, uploadState: 0);
    await dao.applyRemoteLWWBatch([row]);
    api.blobs[_sha(bytes)] = bytes;
    await svc.enqueueDownload('d', userInitiated: true);
    expect(await store.exists(_sha(bytes)), isTrue);
    expect(svc.progress.value.containsKey('d'), isFalse);
  });

  test('download con .part esistente: riprende con Range', () async {
    final bytes = _pdf(300);
    final sha = _sha(bytes);
    await dao.applyRemoteLWWBatch([_row('d', bytes, uploadState: 0)]);
    api.blobs[sha] = bytes;
    final part = await store.partFor(sha);
    await part.parent.create(recursive: true);
    await part.writeAsBytes(bytes.sublist(0, 120));
    await svc.enqueueDownload('d', userInitiated: true);
    expect(api.rangeStarts.first, 120);
    expect(await store.exists(sha), isTrue);
    expect(await File(p.join(tmp.path, 'att', sha.substring(0, 2), sha)).readAsBytes(), bytes);
  });

  test('download corrotto: un nuovo tentativo poi errore "corrotto"', () async {
    final bytes = _pdf(300);
    await dao.applyRemoteLWWBatch([_row('d', bytes, uploadState: 0)]);
    api.blobs[_sha(bytes)] = bytes;
    api.corruptDownloads = true;
    await svc.enqueueDownload('d', userInitiated: true);
    expect(api.downloadCalls, 2);
    expect(await store.exists(_sha(bytes)), isFalse);
    expect(svc.progress.value['d']?.error, TransferError.corrupted);
  });

  test('download oltre la size dichiarata: interrotto e .part eliminato', () async {
    final bytes = _pdf(300);
    final sha = _sha(bytes);
    await dao.applyRemoteLWWBatch([_row('d', bytes, uploadState: 0)]);
    api.blobs[sha] = bytes;
    api.extraDownloadBytes = 5000;
    await svc.enqueueDownload('d', userInitiated: true);
    expect(svc.progress.value['d']?.error, TransferError.corrupted);
    expect(await store.exists(sha), isFalse);
    expect(await (await store.partFor(sha)).exists(), isFalse);
  });

  test('blob_not_found: stato "mancante sul server"', () async {
    final bytes = _pdf(100);
    await dao.applyRemoteLWWBatch([_row('d', bytes, uploadState: 0)]);
    await svc.enqueueDownload('d', userInitiated: true);
    expect(svc.progress.value['d']?.error, TransferError.missingOnServer);
  });

  test('auto-download: small salta i file grandi, never non scarica', () async {
    final small = _pdf(100);
    final big = _pdf(6 * 1024 * 1024);
    await dao.applyRemoteLWWBatch([
      _row('s', small, uploadState: 0),
      _row('b', big, uploadState: 0),
    ]);
    api.blobs[_sha(small)] = small;
    api.blobs[_sha(big)] = big;

    svc.dispose();
    svc = build(policy: AttachmentAutoDownload.never);
    await svc.pump();
    expect(api.downloadCalls, 0);

    svc.dispose();
    svc = build(policy: AttachmentAutoDownload.small);
    await svc.pump();
    expect(await store.exists(_sha(small)), isTrue);
    expect(await store.exists(_sha(big)), isFalse);
  });

  test('invalidate() durante un PATCH: nessuna scrittura sul DB', () async {
    final bytes = _pdf(450);
    await addLocal('a', bytes);
    final entered = Completer<void>();
    api.patchEntered = entered;
    api.patchGate = Completer<void>();
    final f = svc.pump();
    await entered.future;
    svc.invalidate();
    api.patchGate!.complete();
    await f;
    // L'upload è stato annullato: lo stato non è passato a 0 per il vecchio account.
    expect((await dao.getById('a'))!.uploadState, 1);
    expect(api.patchCalls, 1);
  });
}
