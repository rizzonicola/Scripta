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
  int configCalls = 0;
  Duration downloadDelay = Duration.zero;
  final List<int> rangeStarts = [];
  final List<int> patchSizes = [];
  int extraDownloadBytes = 0;
  BlobConfig? config;
  int createdChunkBytes = 100;

  /// Server ostile/buggato (R-01): ack 204 senza progresso, o +1 byte.
  bool ackZeroProgress = false;
  bool ackPlusOne = false;

  @override
  Future<BlobConfig> getConfig({
    required String baseUrl,
    required String token,
  }) async {
    configCalls++;
    return config ??
        BlobConfig(chunkBytes: chunk, minChunkBytes: 10, maxChunkBytes: 1000);
  }

  @override
  Future<BlobUploadSession> createUpload({
    required String baseUrl,
    required String token,
    required String sha256,
    required int size,
    String? mime,
  }) async {
    if (createError != null) throw createError!;
    if (existsAlready) {
      return const BlobUploadSession(status: BlobUploadStatus.exists);
    }
    expectedSha = sha256;
    expectedSize = size;
    return BlobUploadSession(
      status: received.isEmpty
          ? BlobUploadStatus.created
          : BlobUploadStatus.resumed,
      uploadId: 'up1',
      offset: received.length,
      chunkBytes: createdChunkBytes,
    );
  }

  @override
  Future<int> headUpload({
    required String baseUrl,
    required String token,
    required String uploadId,
  }) async {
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
    if (ackZeroProgress) {
      return BlobPatchResult(complete: false, newOffset: offset);
    }
    if (ackPlusOne) {
      received.add(bytes.first);
      return BlobPatchResult(complete: false, newOffset: received.length);
    }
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
    if (downloadDelay > Duration.zero) {
      await Future<void>.delayed(downloadDelay);
    }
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

AttachmentRow _row(String id, Uint8List bytes, {int uploadState = 1}) =>
    AttachmentRow(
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
    Future<bool> Function(bool interactive)? localNetworkGate,
    bool Function()? canTransfer,
    bool Function()? transferBlockedOnlyByUnknownCaps,
  }) => AttachmentTransferService(
    dao: dao,
    store: store,
    api: api,
    authorized: <T>(request) => request('https://notes.example.com', 'tok'),
    canTransfer: canTransfer ?? () => true,
    transferBlockedOnlyByUnknownCaps: transferBlockedOnlyByUnknownCaps,
    autoDownloadPolicy: () => policy,
    onUploaded: () => uploaded++,
    onQuotaExceeded: () => quota++,
    localNetworkGate: localNetworkGate,
    delay: (_) async {}, // nessuna attesa reale nei test
  );

  setUp(() async {
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    tmp = await Directory.systemTemp.createTemp('scripta_transfer_');
    AppDatabase.debugDatabasePathOverride = p.join(tmp.path, 'db.sqlite');
    store = AttachmentStore(
      rootProvider: () async => Directory(p.join(tmp.path, 'att')),
    );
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

  Future<AttachmentRow> addLocal(
    String id,
    Uint8List bytes, {
    int state = 1,
  }) async {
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

  test(
    'il blocco non supera mai 4 MiB anche con min_chunk_bytes alto',
    () async {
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
    },
  );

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

  test(
    'download fallito per rete: "Riprova" dell\'utente scarica subito',
    () async {
      final bytes = _pdf(300);
      await dao.applyRemoteLWWBatch([_row('d', bytes, uploadState: 0)]);
      // Il blob non c'è ancora sul fake: 404 => "mancante"; poi compare.
      await svc.enqueueDownload('d', userInitiated: true);
      expect(svc.progress.value['d']?.error, TransferError.missingOnServer);
      api.blobs[_sha(bytes)] = bytes;
      await svc.enqueueDownload('d', userInitiated: true);
      expect(await store.exists(_sha(bytes)), isTrue);
      expect(svc.progress.value.containsKey('d'), isFalse);
    },
  );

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

  test('422 invalid_size: upload_state = 2 (rifiutato, non ritentato)',
      () async {
    await addLocal('a', _pdf(100));
    api.createError = BlobApiException('size', 422, code: 'invalid_size');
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
    expect(
      await File(p.join(tmp.path, 'att', sha.substring(0, 2), sha))
          .readAsBytes(),
      bytes,
    );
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

  test(
    'download oltre la size dichiarata: interrotto e .part eliminato',
    () async {
      final bytes = _pdf(300);
      final sha = _sha(bytes);
      await dao.applyRemoteLWWBatch([_row('d', bytes, uploadState: 0)]);
      api.blobs[sha] = bytes;
      api.extraDownloadBytes = 5000;
      await svc.enqueueDownload('d', userInitiated: true);
      expect(svc.progress.value['d']?.error, TransferError.corrupted);
      expect(await store.exists(sha), isFalse);
      expect(await (await store.partFor(sha)).exists(), isFalse);
    },
  );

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

  test('quota dopo invalidate() (logout/endSession): niente callback, '
      'progress o pausa per la nuova sessione', () async {
    final bytes = _pdf(450);
    await addLocal('a', bytes);
    api.patchError = BlobApiException('q', 409, code: 'quota_exceeded');
    final entered = Completer<void>();
    api.patchEntered = entered;
    api.patchGate = Completer<void>();
    final f = svc.pump();
    await entered.future;
    // Logout/endSession mentre il PATCH è in volo: la sessione muore
    // prima che il server risponda quota esaurita.
    svc.invalidate();
    api.patchGate!.complete();
    await f;
    // Il fallimento appartiene alla sessione morta: nessuna callback
    // (banner/flag persistito restano azzerati), nessun progress
    // riacceso dopo la pulizia di invalidate(), riga ancora pending.
    expect(quota, 0);
    expect(svc.progress.value.containsKey('a'), isFalse);
    expect((await dao.getById('a'))!.uploadState, 1);

    // La pausa quota della sessione morta non blocca la nuova: il
    // pump successivo riprova subito e la quota, se ancora esaurita,
    // segnala allora.
    api.patchGate = null;
    api.patchEntered = null;
    await svc.pump();
    expect(quota, 1);
    expect(svc.progress.value['a']?.error, TransferError.quota);
  });

  // ---- bonifica 2026-12-28: ATT-01/03/08 -------------------------------

  AttachmentRow remoteRow(
    String id, {
    required int sizeBytes,
    String kind = 'pdf',
    String mime = 'application/pdf',
    String? sha,
  }) => AttachmentRow(
    id: id,
    name: '$id.pdf',
    folderId: null,
    kind: kind,
    mime: mime,
    sizeBytes: sizeBytes,
    sha256: sha ?? 'a' * 64,
    isFavorite: false,
    isPinned: false,
    createdAt: 1,
    updatedAt: 1,
    deletedAt: null,
    uploadState: 0,
  );

  test(
    'download NON rifiutato se size oltre max_file_bytes attuale (R-06)',
    () async {
      // max_file_bytes è un limite di upload: un file caricato quando il
      // server consentiva di più resta scaricabile anche se l'admin ha
      // poi abbassato il limite. Vale solo il tetto assoluto locale.
      api.config = const BlobConfig(maxFileBytes: 1000);
      final bytes = _pdf(5000);
      await dao.applyRemoteLWWBatch([_row('big', bytes, uploadState: 0)]);
      api.blobs[_sha(bytes)] = bytes;
      await svc.enqueueDownload('big', userInitiated: true);
      expect(api.downloadCalls, 1);
      expect(await store.exists(_sha(bytes)), isTrue);
      expect(svc.progress.value.containsKey('big'), isFalse);
    },
  );

  test('ack a progresso zero: niente loop, errore di rete (R-01)', () async {
    api.ackZeroProgress = true;
    await addLocal('a', _pdf(450));
    await svc.pump();
    // Tentativi limitati (non un loop infinito che blocca la coda).
    expect(api.patchCalls, lessThanOrEqualTo(5));
    expect(svc.progress.value['a']?.error, TransferError.network);
    expect((await dao.getById('a'))!.uploadState, 1); // resta pending
  });

  test('ack +1 byte a giro: giri limitati, errore di rete (R-01)', () async {
    api.ackPlusOne = true;
    await addLocal('a', _pdf(450));
    await svc.pump();
    expect(api.patchCalls, lessThanOrEqualTo(40));
    expect(svc.progress.value['a']?.error, TransferError.network);
    expect((await dao.getById('a'))!.uploadState, 1);
  });

  test(
    'download rifiutato con size_bytes non positivo o astronomico',
    () async {
      await dao.applyRemoteLWWBatch([
        remoteRow('zero', sizeBytes: 0),
        remoteRow('huge', sizeBytes: 500000000000, sha: 'b' * 64),
      ]);
      await svc.enqueueDownload('zero', userInitiated: true);
      await svc.enqueueDownload('huge', userInitiated: true);
      expect(api.downloadCalls, 0);
      expect(svc.progress.value['zero']?.error, TransferError.corrupted);
      expect(svc.progress.value['huge']?.error, TransferError.corrupted);
    },
  );

  test('download rifiutato con kind/mime incoerenti (ATT-03)', () async {
    await dao.applyRemoteLWWBatch([
      remoteRow('mix', sizeBytes: 100, kind: 'image', mime: 'application/pdf'),
      remoteRow(
        'bad',
        sizeBytes: 100,
        kind: 'pdf',
        mime: 'text/html',
        sha: 'c' * 64,
      ),
    ]);
    await svc.enqueueDownload('mix', userInitiated: true);
    await svc.enqueueDownload('bad', userInitiated: true);
    expect(api.downloadCalls, 0);
    expect(svc.progress.value['mix']?.error, TransferError.corrupted);
    expect(svc.progress.value['bad']?.error, TransferError.corrupted);
  });

  test(
    'byte PDF dichiarati PNG: ri-sniff rifiuta la promozione (ATT-03)',
    () async {
      final bytes = _pdf(300);
      final row = remoteRow(
        'd',
        sizeBytes: bytes.length,
        kind: 'image',
        mime: 'image/png',
        sha: _sha(bytes),
      );
      await dao.applyRemoteLWWBatch([row]);
      api.blobs[_sha(bytes)] = bytes;
      await svc.enqueueDownload('d', userInitiated: true);
      expect(await store.exists(_sha(bytes)), isFalse);
      expect(svc.progress.value['d']?.error, TransferError.corrupted);
    },
  );

  test(
    'max_file_bytes server enorme: tetto locale assoluto (ATT-01/10)',
    () async {
      api.config = const BlobConfig(
        maxFileBytes: 500 * 1024 * 1024 * 1024,
        chunkBytes: 100,
        minChunkBytes: 10,
        maxChunkBytes: 1000,
      );
      await addLocal('a', _pdf(100));
      await svc.pump(); // carica la config
      expect(svc.maxFileBytes, kAttachmentAbsoluteMaxBytes);
    },
  );

  test(
    'upload rifiutato se il blob locale non corrisponde alla riga',
    () async {
      final bytes = _pdf(300);
      final row = await addLocal('a', bytes);
      // Tronca il blob dopo la creazione della riga (bit-rot / ripristino).
      final f = await store.fileFor(row.sha256);
      await f.writeAsBytes(bytes.sublist(0, 100));
      await svc.pump();
      expect(api.patchCalls, 0);
      expect(svc.progress.value['a']?.error, TransferError.corrupted);
      expect(
        (await dao.getById('a'))!.uploadState,
        1,
      ); // non rifiutato dal server
    },
  );

  test('blob locale troncato: il download lo sostituisce (ATT-08)', () async {
    final bytes = _pdf(300);
    final sha = _sha(bytes);
    await dao.applyRemoteLWWBatch([_row('d', bytes, uploadState: 0)]);
    final f = await store.fileFor(sha);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(bytes.sublist(0, 50)); // presente ma troncato
    api.blobs[sha] = bytes;
    await svc.enqueueDownload('d', userInitiated: true);
    expect(api.downloadCalls, 1);
    expect(await f.readAsBytes(), bytes);
  });

  test('gate LAN negato: pump automatico senza rete/prompt, download e '
      'retry espliciti interattivi', () async {
    final gateCalls = <bool>[];
    svc.dispose();
    svc = build(
      localNetworkGate: (interactive) async {
        gateCalls.add(interactive);
        return false;
      },
    );
    final bytes = _pdf(300);
    await addLocal('a', bytes);
    await dao.applyRemoteLWWBatch([_row('d', _pdf(200), uploadState: 0)]);

    // Pump automatico: controllo non interattivo UNA volta per
    // giro, zero richieste, righe ancora in attesa.
    await svc.pump();
    expect(gateCalls, [false]);
    expect(api.configCalls, 0);
    expect(api.patchCalls, 0);
    expect(api.downloadCalls, 0);
    expect(svc.progress.value['a']?.error, TransferError.network);
    expect((await dao.getById('a'))!.uploadState, 1);

    // Download esplicito: prompt consentito, zero rete se negato.
    await svc.enqueueDownload('d', userInitiated: true);
    expect(gateCalls, [false, true]);
    expect(api.downloadCalls, 0);
    expect(svc.progress.value['d']?.error, TransferError.network);

    // Retry upload esplicito: prompt consentito, zero rete.
    await svc.retryUpload('a');
    expect(gateCalls, [false, true, true]);
    expect(api.patchCalls, 0);
    expect(api.configCalls, 0);
  });

  test('download esplicito accodato dietro pump automatico: il giro '
      'successivo è interattivo', () async {
    final gateCalls = <bool>[];
    final firstGate = Completer<void>();
    svc.dispose();
    svc = build(
      localNetworkGate: (interactive) async {
        gateCalls.add(interactive);
        if (gateCalls.length == 1) await firstGate.future;
        return false;
      },
    );
    await dao.applyRemoteLWWBatch([_row('d', _pdf(200), uploadState: 0)]);

    final pumping = svc.pump();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final downloading = svc.enqueueDownload('d', userInitiated: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    firstGate.complete();
    await pumping;
    await downloading;

    expect(gateCalls, [false, true]);
    expect(api.downloadCalls, 0);
  });

  test('caps ignote: esplicito chiede il gate, automatico e '
      'transizione/auth-blocked no', () async {
    final gateCalls = <bool>[];
    var gateAllowed = false;
    svc.dispose();
    svc = build(
      canTransfer: () => false,
      transferBlockedOnlyByUnknownCaps: () => true,
      localNetworkGate: (interactive) async {
        gateCalls.add(interactive);
        return gateAllowed;
      },
    );
    final bytes = _pdf(300);
    await addLocal('a', bytes);
    await dao.applyRemoteLWWBatch([_row('d', _pdf(200), uploadState: 0)]);

    // Pump automatico: nessun prompt, nessun gate.
    await svc.pump();
    expect(gateCalls, isEmpty);

    // Download esplicito, gate negato: prompt, zero rete, errore.
    await svc.enqueueDownload('d', userInitiated: true);
    expect(gateCalls, [true]);
    expect(api.downloadCalls, 0);
    expect(svc.progress.value['d']?.error, TransferError.network);

    // Gate concesso ma caps ancora ignote: errore, coda intatta.
    gateAllowed = true;
    await svc.enqueueDownload('d', userInitiated: true);
    expect(gateCalls, [true, true]);
    expect(api.downloadCalls, 0);
    expect(svc.progress.value['d']?.error, TransferError.network);

    // Retry upload esplicito: prompt consentito.
    gateAllowed = false;
    await svc.retryUpload('a');
    expect(gateCalls, [true, true, true]);
    expect(api.patchCalls, 0);
    expect(api.configCalls, 0);

    // Bloccato per altro motivo (transizione/auth-blocked):
    // nessun prompt nemmeno su azione esplicita.
    svc.dispose();
    svc = build(
      canTransfer: () => false,
      transferBlockedOnlyByUnknownCaps: () => false,
      localNetworkGate: (interactive) async {
        gateCalls.add(interactive);
        return true;
      },
    );
    await svc.enqueueDownload('d', userInitiated: true);
    await svc.retryUpload('a');
    await svc.pump(interactive: true);
    expect(gateCalls, [true, true, true], reason: 'nessun nuovo gate');
    expect(api.downloadCalls, 0);
    expect(api.patchCalls, 0);
  });
}
