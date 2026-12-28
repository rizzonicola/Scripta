// End-to-end REALE (server Go avviato a parte): upload a blocchi, dedupe
// (`exists`), download con verifica hash. Saltato di default: si abilita con
// LIVE_BACKEND_URL + LIVE_USER + LIVE_PASS, es.
//   LIVE_BACKEND_URL=http://127.0.0.1:18090 LIVE_USER=alice \
//   LIVE_PASS='<password>' flutter test test/live_attachments_e2e_test.dart
// LIVE_PDF è opzionale (default: test/fixtures/attachments/sample.pdf).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/features/attachments/models/attachment_auto_download.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/attachments/services/attachment_transfer_service.dart';
import 'package:scripta/features/attachments/services/blob_api_service.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';

void main() {
  final env = Platform.environment;
  final baseUrl = env['LIVE_BACKEND_URL'];
  final user = env['LIVE_USER'];
  final pass = env['LIVE_PASS'];
  final pdfPath = env['LIVE_PDF'] ?? 'test/fixtures/attachments/sample.pdf';
  // TEST-07: nessuna credenziale di default; senza tutte le env il test si
  // salta esplicitamente (skip visibile, non un falso verde).
  final skip = baseUrl == null || user == null || pass == null
      ? 'server reale non configurato: servono LIVE_BACKEND_URL, LIVE_USER, '
            'LIVE_PASS (nessun default)'
      : false;

  TestWidgetsFlutterBinding.ensureInitialized();

  test('upload, dedupe e download reali contro il backend', () async {
    // flutter_test installa un HttpClient finto: qui serve la rete vera.
    HttpOverrides.global = null;

    final tmp = Directory.systemTemp.createTempSync('scripta_live_e2e_');
    final dbPath = p.join(tmp.path, 'e2e.db');
    addTearDown(() async {
      await AppDatabase.instance.close();
      AppDatabase.debugDatabasePathOverride = null;
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = dbPath;

    final login = await SyncApiService().login(
      baseUrl: baseUrl!,
      username: user!,
      password: pass!,
    );
    expect(login.token, isNotEmpty);

    final store = AttachmentStore(
      rootProvider: () async => Directory(p.join(tmp.path, 'attachments')),
    );
    final dao = AttachmentsDao();
    final api = BlobApiService();
    addTearDown(api.close);
    final service = AttachmentTransferService(
      dao: dao,
      store: store,
      api: api,
      authorized: <T>(request) => request(baseUrl, login.token),
      canTransfer: () => true,
      autoDownloadPolicy: () => AttachmentAutoDownload.always,
    );
    addTearDown(service.dispose);

    final ingested = await store.ingestFile(File(pdfPath), maxBytes: 10 << 20);
    expect(ingested.mime, 'application/pdf');
    final now = DateTime.now().millisecondsSinceEpoch;
    AttachmentRow row(String id) => AttachmentRow(
      id: id,
      name: 'e2e.pdf',
      folderId: null,
      kind: 'pdf',
      mime: ingested.mime,
      sizeBytes: ingested.sizeBytes,
      sha256: ingested.sha256,
      isFavorite: false,
      isPinned: false,
      createdAt: now,
      updatedAt: now,
      deletedAt: null,
      uploadState: 1,
    );
    await dao.insert(row('e2e-live-1'));
    await dao.insert(row('e2e-live-2')); // stesso sha: deve usare `exists`

    await service.pump();
    await _wait(
      () async =>
          (await dao.getById('e2e-live-1'))?.uploadState == 0 &&
          (await dao.getById('e2e-live-2'))?.uploadState == 0,
      'upload non completato',
    );

    // Forza il download: file locale rimosso, riga ancora attiva.
    final local = await store.fileFor(ingested.sha256);
    await local.delete();
    expect(await store.exists(ingested.sha256), isFalse);
    await service.enqueueDownload('e2e-live-1', userInitiated: true);
    await _wait(() => store.exists(ingested.sha256), 'download non completato');
    await store.verifyFile(ingested.sha256, ingested.sizeBytes);
    expect(await local.length(), ingested.sizeBytes);
    expect(await local.readAsBytes(), await File(pdfPath).readAsBytes());
  }, skip: skip);
}

Future<void> _wait(
  Future<bool> Function() condition,
  String reason, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) fail(reason);
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}
