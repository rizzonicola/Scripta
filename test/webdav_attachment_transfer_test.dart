import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/features/attachments/models/attachment_auto_download.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/attachments/services/attachment_transfer_service.dart';
import 'package:scripta/features/attachments/services/blob_api_service.dart';
import 'package:scripta/features/sync/webdav/webdav_attachment_adapter.dart';
import 'package:scripta/features/sync/webdav/webdav_client.dart';
import 'package:scripta/features/sync/webdav/webdav_errors.dart';

import 'support/fake_webdav_server.dart';

Uint8List pdf() => Uint8List.fromList([
  ...'%PDF-1.4\n'.codeUnits,
  ...List<int>.filled(100, 0x20),
  ...'%%EOF'.codeUnits,
]);

AttachmentRow row(String id, List<int> bytes, int uploadState) => AttachmentRow(
  id: id,
  name: 'doc.pdf',
  folderId: null,
  kind: 'pdf',
  mime: 'application/pdf',
  sizeBytes: bytes.length,
  sha256: sha256.convert(bytes).toString(),
  isFavorite: false,
  isPinned: false,
  createdAt: 1000,
  updatedAt: 2000,
  deletedAt: null,
  uploadState: uploadState,
);

class _StalePendingDao extends AttachmentsDao {
  _StalePendingDao(this.stale);
  final AttachmentRow stale;

  @override
  Future<List<AttachmentRow>> getPendingUploads() async => [stale];
}

class _ThrowingGetByIdDao extends AttachmentsDao {
  _ThrowingGetByIdDao(this.badId);
  final String badId;

  @override
  Future<AttachmentRow?> getById(String id) async {
    if (id == badId) throw StateError('riga illeggibile');
    return super.getById(id);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late AttachmentStore store;
  late AttachmentsDao dao;

  setUp(() async {
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    tmp = await Directory.systemTemp.createTemp('scripta_webdav_transfer_');
    AppDatabase.debugDatabasePathOverride = p.join(tmp.path, 'test.db');
    store = AttachmentStore(
      rootProvider: () async => Directory(p.join(tmp.path, 'store')),
    );
    dao = AttachmentsDao();
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  AttachmentTransferService service({
    required WebDavBlobTransfer upload,
    required WebDavBlobTransfer download,
    void Function()? onUploaded,
    void Function()? onQuota,
    AttachmentsDao? daoOverride,
    AttachmentAutoDownload policy = AttachmentAutoDownload.never,
  }) => AttachmentTransferService(
    dao: daoOverride ?? dao,
    store: store,
    api: BlobApiService(),
    authorized: <T>(call) async => throw StateError('backend non usato'),
    canTransfer: () => true,
    autoDownloadPolicy: () => policy,
    isWebDavTransport: () => true,
    webdavUpload: upload,
    webdavDownload: download,
    onUploaded: onUploaded,
    onQuotaExceeded: onQuota,
  );

  test('upload WebDAV: pending caricato, markUploaded, onUploaded', () async {
    final bytes = pdf();
    await store.ingestStream(
      source: Stream.value(bytes),
      fileName: 'doc.pdf',
      maxBytes: 10000,
    );
    await dao.insert(row('00000000-0000-4000-8000-000000000007', bytes, 1));
    var uploaded = 0;
    var notified = 0;
    final svc = service(
      upload: (r, onProgress, {beforeMove}) async {
        uploaded++;
        onProgress(r.sizeBytes, r.sizeBytes);
      },
      download: (r, onProgress, {beforeMove}) async => fail('nessun download atteso'),
      onUploaded: () => notified++,
    );
    await svc.pump();
    expect(uploaded, 1);
    expect(notified, 1);
    final rows = await dao.getAllActive();
    expect(rows.single.uploadState, 0);
  });

  test('download manuale WebDAV anche con policy never', () async {
    final bytes = pdf();
    final placeholder = row('00000000-0000-4000-8000-000000000008', bytes, 0);
    await dao.insert(placeholder);
    expect(await store.exists(placeholder.sha256), isFalse);
    final svc = service(
      upload: (r, onProgress, {beforeMove}) async => fail('nessun upload atteso'),
      download: (r, onProgress, {beforeMove}) async {
        await store.ingestStream(
          source: Stream.value(bytes),
          fileName: r.name,
          maxBytes: 10000,
        );
        onProgress(bytes.length, bytes.length);
      },
    );
    await svc.pump();
    expect(await store.exists(placeholder.sha256), isFalse);
    await svc.enqueueDownload(placeholder.id, userInitiated: true);
    expect(await store.exists(placeholder.sha256), isTrue);
  });

  test('quota WebDAV: pausa e callback, resta pending', () async {
    final bytes = pdf();
    await store.ingestStream(
      source: Stream.value(bytes),
      fileName: 'doc.pdf',
      maxBytes: 10000,
    );
    await dao.insert(row('00000000-0000-4000-8000-000000000009', bytes, 1));
    var quota = 0;
    final svc = service(
      upload: (r, onProgress, {beforeMove}) async =>
          throw const WebDavTransferFailure(TransferError.quota, quota: true),
      download: (r, onProgress, {beforeMove}) async {},
      onQuota: () => quota++,
    );
    await svc.pump();
    expect(quota, 1);
    expect((await dao.getAllActive()).single.uploadState, 1);
  });

  test('quota WebDAV dopo invalidate() (disconnect/switch): niente '
      'callback, progress o pausa per la nuova sessione', () async {
    final bytes = pdf();
    await store.ingestStream(
      source: Stream.value(bytes),
      fileName: 'doc.pdf',
      maxBytes: 10000,
    );
    const id = '00000000-0000-4000-8000-000000000014';
    await dao.insert(row(id, bytes, 1));
    var quota = 0;
    final entered = Completer<void>();
    final gate = Completer<void>();
    var gated = true;
    final svc = service(
      upload: (r, onProgress, {beforeMove}) async {
        if (gated) {
          entered.complete();
          await gate.future;
        }
        throw const WebDavTransferFailure(TransferError.quota, quota: true);
      },
      download: (r, onProgress, {beforeMove}) async {},
      onQuota: () => quota++,
    );
    final f = svc.pump();
    await entered.future;
    // Disconnect/switch mentre l'upload è in volo: la sessione muore
    // prima che il server risponda 507.
    svc.invalidate();
    gate.complete();
    await f;
    // Il fallimento appartiene alla sessione morta: nessuna callback
    // (banner/flag persistito restano azzerati), nessun progress
    // riacceso dopo la pulizia di invalidate(), riga ancora pending.
    expect(quota, 0);
    expect(svc.progress.value.containsKey(id), isFalse);
    expect((await dao.getAllActive()).single.uploadState, 1);

    // La pausa quota della sessione morta non blocca la nuova: il
    // pump successivo riprova subito e la quota, se ancora esaurita,
    // segnala allora.
    gated = false;
    await svc.pump();
    expect(quota, 1);
    expect(svc.progress.value[id]?.error, TransferError.quota);
  });

  test('adapter: blob locale corrotto stessa dimensione, nessun PUT', () async {
    final bytes = pdf();
    final ingested = await store.ingestStream(
      source: Stream.value(bytes),
      fileName: 'doc.pdf',
      maxBytes: 10000,
    );
    final file = await store.fileFor(ingested.sha256);
    final corrupted = List<int>.of(bytes)..[20] = 0x21;
    await file.writeAsBytes(corrupted, flush: true);
    final server = FakeWebDavServer();
    server.seedCollection(['dav', 'Scripta', 'attachments']);
    final adapter = WebDavAttachmentAdapter(
      client: WebDavClient(
        baseUrl: 'https://dav.example.com/dav/Scripta',
        username: 'user',
        password: 'app-password',
        httpClient: server.client,
      ),
      store: store,
    );
    await expectLater(
      adapter.upload(row('00000000-0000-4000-8000-000000000010', bytes, 1)),
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.localError,
        ),
      ),
    );
    expect(server.requests.where((r) => r.method == 'PUT'), isEmpty);
  });

  test('adapter: upload e download stesso id serializzati', () async {
    final bytes = pdf();
    await store.ingestStream(
      source: Stream.value(bytes),
      fileName: 'doc.pdf',
      maxBytes: 10000,
    );
    final server = FakeWebDavServer();
    server.seedCollection(['dav', 'Scripta', 'attachments']);
    WebDavAttachmentAdapter make() => WebDavAttachmentAdapter(
      client: WebDavClient(
        baseUrl: 'https://dav.example.com/dav/Scripta',
        username: 'user',
        password: 'app-password',
        httpClient: server.client,
      ),
      store: store,
    );
    final r = row('00000000-0000-4000-8000-000000000012', bytes, 1);
    // Download partito mentre l'upload è in corso: deve attendere il
    // MOVE, non scaricare in parallelo lo stesso id.
    final uploading = make().upload(r);
    final downloading = make().download(r);
    await Future.wait([uploading, downloading]);
    final methods = server.requests.map((req) => req.method).toList();
    expect(methods.indexOf('GET'), greaterThan(methods.indexOf('MOVE')));
  });

  test('adapter: upload concorrente stesso blob, un solo PUT', () async {
    final bytes = pdf();
    await store.ingestStream(
      source: Stream.value(bytes),
      fileName: 'doc.pdf',
      maxBytes: 10000,
    );
    final server = FakeWebDavServer();
    server.seedCollection(['dav', 'Scripta', 'attachments']);
    WebDavAttachmentAdapter make() => WebDavAttachmentAdapter(
      client: WebDavClient(
        baseUrl: 'https://dav.example.com/dav/Scripta',
        username: 'user',
        password: 'app-password',
        httpClient: server.client,
      ),
      store: store,
    );
    final r = row('00000000-0000-4000-8000-000000000011', bytes, 1);
    await Future.wait([make().upload(r), make().upload(r)]);
    expect(server.requests.where((req) => req.method == 'PUT'), hasLength(1));
  });

  test('adapter: upload concorrenti stesso blob, entrambi i beforeMove '
      'eseguiti, destinazione mutata non sovrascritta', () async {
    final bytes = pdf();
    final mutated = pdf()..[20] = 0x21;
    await store.ingestStream(
      source: Stream.value(bytes),
      fileName: 'doc.pdf',
      maxBytes: 10000,
    );
    final server = FakeWebDavServer();
    server.seedCollection(['dav', 'Scripta', 'attachments']);
    const id = '00000000-0000-4000-8000-000000000015';
    // Destinazione già mutata da un edit esterno rispetto al piano.
    server.seedFile(['dav', 'Scripta', 'attachments', '$id.pdf'], mutated);
    WebDavAttachmentAdapter make() => WebDavAttachmentAdapter(
      client: WebDavClient(
        baseUrl: 'https://dav.example.com/dav/Scripta',
        username: 'user',
        password: 'app-password',
        httpClient: server.client,
      ),
      store: store,
    );
    final r = row(id, bytes, 1);
    var pumpChecked = false;
    // Pump per prima (ricontrollo riga ok), runner agganciato allo
    // stesso volo: la sua guardia destinazione deve girare comunque
    // prima del MOVE e abortire, senza sovrascrivere il mutato.
    final pumping = make().upload(
      r,
      beforeMove: () async => pumpChecked = true,
    );
    final running = make().upload(
      r,
      beforeMove: () async => throw const WebDavException(
        WebDavErrorKind.preconditionFailed,
        statusCode: 412,
        retryable: true,
      ),
    );
    final pumpingExpect = expectLater(
      pumping,
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.preconditionFailed,
        ),
      ),
    );
    final runningExpect = expectLater(
      running,
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.preconditionFailed,
        ),
      ),
    );
    await pumpingExpect;
    await runningExpect;
    expect(pumpChecked, isTrue);
    expect(
      server.fileBytes(['dav', 'Scripta', 'attachments', '$id.pdf']),
      mutated,
    );
    expect(server.requests.where((req) => req.method == 'MOVE'), isEmpty);

    // Ordine inverso: il callback specifico della pump (eccezione
    // privata, es. riga sostituita) abortisce il MOVE; la pump
    // riceve la propria eccezione, il runner un 412 tipizzato, mai
    // l'eccezione privata dell'altro chiamante.
    final running2 = make().upload(r, beforeMove: () async {});
    final pumping2 = make().upload(
      r,
      beforeMove: () async => throw StateError('riga sostituita'),
    );
    final running2Expect = expectLater(
      running2,
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.preconditionFailed,
        ),
      ),
    );
    final pumping2Expect = expectLater(pumping2, throwsStateError);
    await running2Expect;
    await pumping2Expect;
    expect(
      server.fileBytes(['dav', 'Scripta', 'attachments', '$id.pdf']),
      mutated,
    );
    expect(server.requests.where((req) => req.method == 'MOVE'), isEmpty);
  });

  test(
    'adapter: stesso id sha diverso serializzati, verify nel lock',
    () async {
      final bytes1 = pdf();
      final bytes2 = pdf()..[20] = 0x21;
      for (final bytes in [bytes1, bytes2]) {
        await store.ingestStream(
          source: Stream.value(bytes),
          fileName: 'doc.pdf',
          maxBytes: 10000,
        );
      }
      final server = FakeWebDavServer();
      server.seedCollection(['dav', 'Scripta', 'attachments']);
      const id = '00000000-0000-4000-8000-000000000013';
      server.seedFile(['dav', 'Scripta', 'attachments', '$id.pdf'], bytes2);
      WebDavAttachmentAdapter make() => WebDavAttachmentAdapter(
        client: WebDavClient(
          baseUrl: 'https://dav.example.com/dav/Scripta',
          username: 'user',
          password: 'app-password',
          httpClient: server.client,
        ),
        store: store,
      );
      // Upload del vecchio sha + download del nuovo sullo stesso id:
      // mai concorrenti, il GET parte dopo il MOVE.
      final uploading = make().upload(row(id, bytes1, 1));
      final downloading = make().download(row(id, bytes2, 0));
      // Serializzato dopo l'upload: legge i byte appena caricati, non
      // quelli vecchi in parallelo (checksum del nuovo sha atteso).
      final downloadingExpect = expectLater(
        downloading,
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.checksumMismatch,
          ),
        ),
      );
      await uploading;
      await downloadingExpect;
      var methods = server.requests.map((req) => req.method).toList();
      expect(methods.indexOf('GET'), greaterThan(methods.indexOf('MOVE')));

      // Anche verifyExternal sullo stesso id attende l'upload.
      server.requests.clear();
      final uploading2 = make().upload(row(id, bytes1, 1));
      final verifying = make().verifyExternal(
        'attachments/$id.pdf',
        attachmentId: id,
        mime: 'application/pdf',
      );
      await Future.wait([uploading2, verifying]);
      methods = server.requests.map((req) => req.method).toList();
      expect(methods.indexOf('GET'), greaterThan(methods.indexOf('MOVE')));
    },
  );

  test(
    'download WebDAV: errore pre-job su un id non abbandona gli altri',
    () async {
      // Tre placeholder: il primo (per id in coda) fa lanciare
      // getById; gli altri due devono comunque scaricare.
      final rows = <AttachmentRow>[];
      for (var i = 0; i < 3; i++) {
        final bytes = pdf()..[20] = 0x30 + i;
        // updatedAt decrescente: getAllActive ordina DESC, quindi
        // l'id che lancia è davvero il primo in coda.
        final r = row(
          '00000000-0000-4000-8000-${(20 + i).toString().padLeft(12, '0')}',
          bytes,
          0,
        ).copyWith(updatedAt: 3000 - i);
        rows.add(r);
        await dao.insert(r);
      }
      final downloaded = <String>[];
      final svc = service(
        daoOverride: _ThrowingGetByIdDao(rows.first.id),
        policy: AttachmentAutoDownload.always,
        upload: (r, onProgress, {beforeMove}) async => fail('nessun upload atteso'),
        download: (r, onProgress, {beforeMove}) async {
          downloaded.add(r.id);
          onProgress(r.sizeBytes, r.sizeBytes);
        },
      );
      await svc.pump();
      expect(
        downloaded,
        unorderedEquals([rows[1].id, rows[2].id]),
        reason: 'il worker sopravvive all\'errore sul primo id',
      );
    },
  );

  test('pump: riga sostituita durante upload, beforeMove abortisce e '
      'markUploaded non tocca la versione nuova', () async {
    final bytes = pdf();
    final other = pdf()..[20] = 0x21;
    const id = '00000000-0000-4000-8000-000000000030';
    await dao.insert(row(id, bytes, 1));
    var notified = 0;
    final svc = service(
      upload: (r, onProgress, {beforeMove}) async {
        // Il runner applica una versione nuova mentre la pump
        // carica la vecchia: il MOVE non deve atterrare.
        await dao.insert(row(id, other, 0));
        await beforeMove?.call();
        fail('beforeMove doveva abortire');
      },
      download: (r, onProgress, {beforeMove}) async {},
      onUploaded: () => notified++,
    );
    await svc.pump();
    expect(notified, 0);
    final current = (await dao.getAllActive()).single;
    expect(current.sha256, sha256.convert(other).toString());
    expect(current.uploadState, 0);
    expect(svc.progress.value.containsKey(id), isFalse);
  });

  test('pump: rilettura pre-upload salta righe già applicate', () async {
    final bytes = pdf();
    const id = '00000000-0000-4000-8000-000000000031';
    // Riga già caricata/applicata dal runner (stato 0), ma la coda
    // snapshot la vede ancora pending.
    await dao.insert(row(id, bytes, 0));
    var uploads = 0;
    final svc = service(
      daoOverride: _StalePendingDao(row(id, bytes, 1)),
      upload: (r, onProgress, {beforeMove}) async => uploads++,
      download: (r, onProgress, {beforeMove}) async {},
    );
    await svc.pump();
    expect(uploads, 0);
  });

  test('adapter verifyExternal: mime sniffato PNG e zip non conservati',
      () async {
    final server = FakeWebDavServer();
    server.seedCollection(['dav', 'Scripta', 'attachments']);
    const id = '00000000-0000-4000-8000-000000000032';
    final png = Uint8List.fromList([
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
      ...List<int>.filled(100, 0),
    ]);
    final zip = Uint8List.fromList([
      0x50, 0x4B, 0x03, 0x04,
      ...List<int>.filled(100, 0),
    ]);
    WebDavAttachmentAdapter make() => WebDavAttachmentAdapter(
      client: WebDavClient(
        baseUrl: 'https://dav.example.com/dav/Scripta',
        username: 'user',
        password: 'app-password',
        httpClient: server.client,
      ),
      store: store,
    );
    server.seedFile(['dav', 'Scripta', 'attachments', '$id.pdf'], png);
    final verifiedPng = await make().verifyExternal(
      'attachments/$id.pdf',
      attachmentId: id,
      mime: 'application/pdf',
    );
    expect(verifiedPng.mime, 'image/png');
    expect(verifiedPng.stored, isFalse);
    expect(verifiedPng.sha256, sha256.convert(png).toString());
    expect(await store.exists(verifiedPng.sha256), isFalse);

    server.seedFile(['dav', 'Scripta', 'attachments', '$id.pdf'], zip);
    final verifiedZip = await make().verifyExternal(
      'attachments/$id.pdf',
      attachmentId: id,
      mime: 'application/pdf',
    );
    expect(verifiedZip.mime, isNull);
    expect(verifiedZip.stored, isFalse);
    expect(await store.exists(verifiedZip.sha256), isFalse);
  });
}
