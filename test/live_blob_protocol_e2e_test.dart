// E2E di protocollo contro il server Go reale (avviato a parte). Copre §4 del
// contratto: config, creazione/ripresa sessioni, offset mismatch, dedupe,
// completion, download pieno e Range, isolamento fra utenti, errori 413/415/
// 422/429. Saltato di default; si abilita con:
//   LIVE_BACKEND_URL=http://127.0.0.1:18090 LIVE_USER=alice \
//   LIVE_PASS='<password utente 1>' LIVE_USER2=bob LIVE_PASS2='<password utente 2>' \
//   flutter test test/live_blob_protocol_e2e_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/features/attachments/services/blob_api_service.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

String _hex64(int seed) =>
    sha256.convert(utf8.encode('scripta-e2e-$seed')).toString();

void main() {
  final env = Platform.environment;
  final baseUrl = env['LIVE_BACKEND_URL'];
  final user = env['LIVE_USER'];
  final pass = env['LIVE_PASS'];
  final user2 = env['LIVE_USER2'];
  final pass2 = env['LIVE_PASS2'];
  // TEST-07: nessuna credenziale di default. Se manca anche una sola
  // variabile (incluso il secondo utente, per l'isolamento fra utenti) il
  // test si salta esplicitamente invece di provare credenziali note contro
  // il server indicato.
  final skip =
      baseUrl == null ||
          user == null ||
          pass == null ||
          user2 == null ||
          pass2 == null
      ? 'server reale non configurato: servono LIVE_BACKEND_URL, LIVE_USER, '
            'LIVE_PASS, LIVE_USER2, LIVE_PASS2 (nessun default)'
      : false;

  late SyncApiService sync;
  late BlobApiService api;
  late String token;
  late String token2;
  late Uint8List pdfBytes;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // flutter_test installa un HttpClient finto: qui serve la rete vera.
    HttpOverrides.global = null;
    if (skip != false) return;

    sync = SyncApiService();
    api = BlobApiService();
    token = (await sync.login(
      baseUrl: baseUrl!,
      username: user!,
      password: pass!,
    )).token;
    token2 = (await sync.login(
      baseUrl: baseUrl,
      username: user2!,
      password: pass2!,
    )).token;

    // PDF valido (firma nei primi 1024 byte) riempito oltre 1 MiB: serve per
    // provare la ripresa a metà upload e il download Range.
    final fixture = File('test/fixtures/attachments/sample.pdf')
        .readAsBytesSync();
    pdfBytes = Uint8List(1024 * 1024 + 123);
    pdfBytes.setRange(0, fixture.length, fixture);
    // Coda dipendente dal tempo: ogni esecuzione ha uno SHA diverso, così il
    // test è ripetibile sullo stesso server senza trovare il blob già esistente.
    ByteData.sublistView(
      pdfBytes,
      pdfBytes.length - 8,
    ).setUint64(0, DateTime.now().microsecondsSinceEpoch);
  });

  tearDownAll(() {
    if (skip == false) api.close();
  });

  /// Carica il PDF condiviso se non è già presente. I test di sola lettura
  /// (Range, isolamento) non devono dipendere dall'ordine con il test di
  /// upload: con `--name` devono passare da soli.
  Future<void> ensureUploaded() async {
    final sha = _sha(pdfBytes);
    final session = await api.createUpload(
      baseUrl: baseUrl!,
      token: token,
      sha256: sha,
      size: pdfBytes.length,
      mime: 'application/pdf',
    );
    if (session.status == BlobUploadStatus.exists) return;
    await api.patchChunk(
      baseUrl: baseUrl,
      token: token,
      uploadId: session.uploadId!,
      offset: session.offset,
      bytes: pdfBytes.sublist(session.offset),
    );
  }

  test('config: motore allegati attivo e MIME ammessi', () async {
    final config = await api.getConfig(baseUrl: baseUrl!, token: token);
    expect(config.enabled, isTrue);
    expect(config.maxFileBytes, greaterThan(0));
    expect(config.chunkBytes, greaterThan(0));
    expect(config.allowedMime, contains('application/pdf'));
    expect(config.allowedMime, contains('image/png'));
  }, skip: skip);

  test('upload a blocchi con ripresa, offset mismatch e dedupe', () async {
    final sha = _sha(pdfBytes);
    final size = pdfBytes.length;

    final created = await api.createUpload(
      baseUrl: baseUrl!,
      token: token,
      sha256: sha,
      size: size,
      mime: 'application/pdf',
    );
    expect(created.status, BlobUploadStatus.created);
    expect(created.offset, 0);
    final uploadId = created.uploadId!;

    const half = 512 * 1024;
    final first = await api.patchChunk(
      baseUrl: baseUrl,
      token: token,
      uploadId: uploadId,
      offset: 0,
      bytes: pdfBytes.sublist(0, half),
    );
    expect(first.complete, isFalse);
    expect(first.newOffset, half);
    expect(
      await api.headUpload(baseUrl: baseUrl, token: token, uploadId: uploadId),
      half,
    );

    final resumed = await api.createUpload(
      baseUrl: baseUrl,
      token: token,
      sha256: sha,
      size: size,
      mime: 'application/pdf',
    );
    expect(resumed.status, BlobUploadStatus.resumed);
    expect(resumed.uploadId, uploadId);
    expect(resumed.offset, half);

    await expectLater(
      api.patchChunk(
        baseUrl: baseUrl,
        token: token,
        uploadId: uploadId,
        offset: 0,
        bytes: pdfBytes.sublist(0, 10),
      ),
      throwsA(
        isA<BlobOffsetMismatch>().having(
          (e) => e.serverOffset,
          'serverOffset',
          half,
        ),
      ),
    );

    final last = await api.patchChunk(
      baseUrl: baseUrl,
      token: token,
      uploadId: uploadId,
      offset: half,
      bytes: pdfBytes.sublist(half),
    );
    expect(last.complete, isTrue);

    final dedupe = await api.createUpload(
      baseUrl: baseUrl,
      token: token,
      sha256: sha,
      size: size,
      mime: 'application/pdf',
    );
    expect(dedupe.status, BlobUploadStatus.exists);

    final full = await api.download(
      baseUrl: baseUrl,
      token: token,
      sha256: sha,
    );
    expect(full.statusCode, 200);
    expect(full.contentLength, size);
    expect(
      await full.stream.fold<List<int>>([], (a, b) => a..addAll(b)),
      pdfBytes,
    );
  }, skip: skip);

  test('download Range: 206 dal byte richiesto', () async {
    await ensureUploaded();
    final sha = _sha(pdfBytes);
    final part = await api.download(
      baseUrl: baseUrl!,
      token: token,
      sha256: sha,
      rangeStart: 1000,
    );
    expect(part.statusCode, 206);
    final bytes = await part.stream.fold<List<int>>([], (a, b) => a..addAll(b));
    expect(bytes.length, pdfBytes.length - 1000);
    expect(bytes, pdfBytes.sublist(1000));
  }, skip: skip);

  test('blob assente e blob di un altro utente: 404 blob_not_found', () async {
    await expectLater(
      api.download(baseUrl: baseUrl!, token: token, sha256: _hex64(1)),
      throwsA(
        isA<BlobApiException>()
            .having((e) => e.statusCode, 'status', 404)
            .having((e) => e.code, 'code', 'blob_not_found'),
      ),
    );

    // Alice ha appena pubblicato il PDF: Bob non deve riuscire a leggerlo.
    await ensureUploaded();
    await expectLater(
      api.download(baseUrl: baseUrl, token: token2, sha256: _sha(pdfBytes)),
      throwsA(
        isA<BlobApiException>()
            .having((e) => e.statusCode, 'status', 404)
            .having((e) => e.code, 'code', 'blob_not_found'),
      ),
    );
  }, skip: skip);

  test('completion con hash errato: 422 checksum_mismatch', () async {
    final wrong = Uint8List.fromList(pdfBytes.sublist(0, 300 * 1024));
    final declared = _sha([...wrong, 0]);
    final session = await api.createUpload(
      baseUrl: baseUrl!,
      token: token,
      sha256: declared,
      size: wrong.length,
      mime: 'application/pdf',
    );
    expect(session.status, BlobUploadStatus.created);
    await expectLater(
      api.patchChunk(
        baseUrl: baseUrl,
        token: token,
        uploadId: session.uploadId!,
        offset: 0,
        bytes: wrong,
      ),
      throwsA(
        isA<BlobApiException>()
            .having((e) => e.statusCode, 'status', 422)
            .having((e) => e.code, 'code', 'checksum_mismatch'),
      ),
    );
  }, skip: skip);

  test('mime suggerito non ammesso: 415 alla creazione', () async {
    await expectLater(
      api.createUpload(
        baseUrl: baseUrl!,
        token: token,
        sha256: _hex64(4),
        size: 1000,
        mime: 'text/plain',
      ),
      throwsA(
        isA<BlobApiException>()
            .having((e) => e.statusCode, 'status', 415)
            .having((e) => e.code, 'code', 'unsupported_media_type'),
      ),
    );
  }, skip: skip);

  test('byte non ammessi: 415 al completamento', () async {
    final junk = Uint8List.fromList(
      List.generate(300 * 1024, (i) => (i * 37) & 0xff),
    );
    final session = await api.createUpload(
      baseUrl: baseUrl!,
      token: token,
      sha256: _sha(junk),
      size: junk.length,
      mime: 'application/pdf',
    );
    expect(session.status, BlobUploadStatus.created);
    await expectLater(
      api.patchChunk(
        baseUrl: baseUrl,
        token: token,
        uploadId: session.uploadId!,
        offset: 0,
        bytes: junk,
      ),
      throwsA(
        isA<BlobApiException>()
            .having((e) => e.statusCode, 'status', 415)
            .having((e) => e.code, 'code', 'unsupported_media_type'),
      ),
    );
  }, skip: skip);

  test(
    'richieste non valide, file troppo grande, sessioni concorrenti',
    () async {
      await expectLater(
        api.createUpload(
          baseUrl: baseUrl!,
          token: token,
          sha256: 'not-a-sha',
          size: 10,
        ),
        throwsA(
          isA<BlobApiException>()
              .having((e) => e.statusCode, 'status', 400)
              .having((e) => e.code, 'code', 'invalid_request'),
        ),
      );
      await expectLater(
        api.createUpload(
          baseUrl: baseUrl,
          token: token,
          sha256: _hex64(2),
          size: 104857601,
        ),
        throwsA(
          isA<BlobApiException>()
              .having((e) => e.statusCode, 'status', 413)
              .having((e) => e.code, 'code', 'file_too_large'),
        ),
      );

      final ids = <String>[];
      try {
        for (var i = 0; i < 8; i++) {
          final s = await api.createUpload(
            baseUrl: baseUrl,
            token: token,
            sha256: _hex64(100 + i * 10),
            size: 1000,
            mime: 'application/pdf',
          );
          expect(s.status, BlobUploadStatus.created);
          ids.add(s.uploadId!);
        }
        await expectLater(
          api.createUpload(
            baseUrl: baseUrl,
            token: token,
            sha256: _hex64(300),
            size: 1000,
            mime: 'application/pdf',
          ),
          throwsA(
            isA<BlobApiException>().having(
              (e) => e.code,
              'code',
              'too_many_uploads',
            ),
          ),
        );
      } finally {
        for (final id in ids) {
          await api.deleteUpload(baseUrl: baseUrl, token: token, uploadId: id);
        }
      }
    },
    skip: skip,
  );
}
