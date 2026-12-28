import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/features/attachments/models/attachment_model.dart';
import 'package:scripta/features/attachments/services/attachment_exceptions.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';

/// PNG 1x1 valido (firma + chunk minimi).
final Uint8List _png = Uint8List.fromList(const [
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1F,
  0x15,
  0xC4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0A,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0x00,
  0x01,
  0x00,
  0x00,
  0x05,
  0x00,
  0x01,
  0x0D,
  0x0A,
  0x2D,
  0xB4,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
]);

Uint8List _pdf([int extra = 0]) => Uint8List.fromList([
  ...'%PDF-1.4\n'.codeUnits,
  ...List<int>.filled(extra, 0x20),
  ...'%%EOF'.codeUnits,
]);

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

void main() {
  late Directory tmp;
  late AttachmentStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('scripta_store_');
    store = AttachmentStore(
      rootProvider: () async => Directory(p.join(tmp.path, 'attachments')),
    );
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('validazione sha: solo 64 esadecimali minuscoli', () {
    expect(isValidSha256('a' * 64), isTrue);
    expect(isValidSha256('A' * 64), isFalse);
    expect(isValidSha256('a' * 63), isFalse);
    expect(isValidSha256('../${'a' * 61}'), isFalse);
    expect(validSha('zz'), isNull);
  });

  test('il percorso deriva solo dallo sha e resta nella root', () async {
    final sha1 = 'ab${'c' * 62}';
    final sha2 = 'cd${'e' * 62}';
    final root = Directory(p.join(tmp.path, 'attachments'));
    final f1 = await store.fileFor(sha1);
    final f2 = await store.fileFor(sha2);
    final part = await store.partFor(sha1);
    expect(p.isWithin(root.path, f1.path), isTrue);
    expect(p.isWithin(root.path, part.path), isTrue);
    // Sha diversi non possono condividere il file finale, e il file di
    // lavoro non è mai il file finale (altrimenti la promozione lo
    // sovrascriverebbe).
    expect(f1.path, isNot(f2.path));
    expect(part.path, isNot(f1.path));
    expect(
      () => store.fileFor('../etc/passwd'),
      throwsA(isA<AttachmentInvalidShaException>()),
    );
  });

  test('ingest di un PNG: hash, dimensione, tipo', () async {
    final r = await store.ingestStream(
      source: Stream.value(_png),
      fileName: 'foto.PNG',
      maxBytes: 1024,
    );
    expect(r.sha256, _sha(_png));
    expect(r.sizeBytes, _png.length);
    expect(r.mime, 'image/png');
    expect(r.kind, AttachmentKind.image);
    expect(await store.exists(r.sha256), isTrue);
    expect(await store.length(r.sha256), _png.length);
  });

  test(
    'dedupe: due ingest dello stesso contenuto danno un solo file',
    () async {
      final a = await store.ingestStream(
        source: Stream.value(_pdf()),
        fileName: 'a.pdf',
        maxBytes: 1024,
      );
      final b = await store.ingestStream(
        source: Stream.value(_pdf()),
        fileName: 'b.pdf',
        maxBytes: 1024,
      );
      expect(a.sha256, b.sha256);
      final dir = Directory(p.join(tmp.path, 'attachments'));
      final files = dir.listSync(recursive: true).whereType<File>().toList();
      // Un solo file, ed è quello finale dello sha: nessun residuo temporaneo.
      expect(files, hasLength(1));
      expect(
        p.normalize(files.single.path),
        p.normalize((await store.fileFor(a.sha256)).path),
      );
    },
  );

  test('troppo grande: eccezione e nessun residuo', () async {
    await expectLater(
      store.ingestStream(
        source: Stream.fromIterable([_pdf(600), _pdf(600)]),
        fileName: 'big.pdf',
        maxBytes: 1000,
      ),
      throwsA(isA<AttachmentTooLargeException>()),
    );
    final files = Directory(p.join(tmp.path, 'attachments'))
        .listSync(recursive: true)
        .whereType<File>();
    expect(files, isEmpty);
  });

  test('firma errata: formato non supportato', () async {
    await expectLater(
      store.ingestStream(
        source: Stream.value(Uint8List.fromList('non sono un pdf'.codeUnits)),
        fileName: 'finto.pdf',
        maxBytes: 1024,
      ),
      throwsA(isA<AttachmentUnsupportedException>()),
    );
  });

  test('estensione incoerente con il contenuto', () async {
    await expectLater(
      store.ingestStream(
        source: Stream.value(_png),
        fileName: 'foto.pdf',
        maxBytes: 1024,
      ),
      throwsA(isA<AttachmentUnsupportedException>()),
    );
    await expectLater(
      store.ingestStream(
        source: Stream.value(_pdf()),
        fileName: 'doc.docx',
        maxBytes: 1024,
      ),
      throwsA(isA<AttachmentUnsupportedException>()),
    );
  });

  test('sniffMime riconosce le firme del contratto', () {
    expect(
      sniffMime(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0])),
      'image/jpeg',
    );
    expect(sniffMime(Uint8List.fromList('GIF89a....'.codeUnits)), 'image/gif');
    expect(sniffMime(Uint8List.fromList('GIF87a....'.codeUnits)), 'image/gif');
    expect(
      sniffMime(Uint8List.fromList('RIFF\x00\x00\x00\x00WEBPVP8 '.codeUnits)),
      'image/webp',
    );
    expect(
      sniffMime(Uint8List.fromList('RIFF\x00\x00\x00\x00WAVEfmt '.codeUnits)),
      isNull,
    );
    expect(sniffMime(Uint8List.fromList('<svg xmlns=""/>'.codeUnits)), isNull);
  });

  test('verifyFile: ok e corrotto', () async {
    final r = await store.ingestStream(
      source: Stream.value(_pdf()),
      fileName: 'a.pdf',
      maxBytes: 1024,
    );
    await store.verifyFile(r.sha256, r.sizeBytes); // non lancia
    await expectLater(
      store.verifyFile(r.sha256, r.sizeBytes + 1),
      throwsA(isA<AttachmentCorruptedException>()),
    );
    expect(await store.exists(r.sha256), isFalse); // eliminato
  });

  test('verifyAndPromotePart promuove un .part corretto', () async {
    final bytes = _pdf(50);
    final sha = _sha(bytes);
    final part = await store.partFor(sha);
    await part.parent.create(recursive: true);
    await part.writeAsBytes(bytes);
    await store.verifyAndPromotePart(sha, bytes.length);
    expect(await store.exists(sha), isTrue);
    expect(await part.exists(), isFalse);
  });

  test('verifyAndPromotePart con hash errato elimina il .part', () async {
    final bytes = _pdf(50);
    final bad = _pdf(51); // contenuto diverso
    final sha = _sha(bytes);
    final part = await store.partFor(sha);
    await part.parent.create(recursive: true);
    await part.writeAsBytes(bad);
    await expectLater(
      store.verifyAndPromotePart(sha, bad.length),
      throwsA(isA<AttachmentCorruptedException>()),
    );
    expect(await part.exists(), isFalse);
    expect(await store.exists(sha), isFalse);
  });

  test('gc elimina i file non in uso e i .part vecchi', () async {
    final keep = await store.ingestStream(
      source: Stream.value(_pdf(1)),
      fileName: 'k.pdf',
      maxBytes: 1024,
    );
    final drop = await store.ingestStream(
      source: Stream.value(_pdf(2)),
      fileName: 'd.pdf',
      maxBytes: 1024,
    );
    final oldPartSha = 'e' * 64;
    final oldPart = await store.partFor(oldPartSha);
    await oldPart.parent.create(recursive: true);
    await oldPart.writeAsBytes([1, 2, 3]);
    await oldPart.setLastModified(
      DateTime.now().subtract(const Duration(hours: 30)),
    );
    final freshSha = 'f' * 64;
    final freshPart = await store.partFor(freshSha);
    await freshPart.parent.create(recursive: true);
    await freshPart.writeAsBytes([1]);

    await store.gc({keep.sha256}, minAge: Duration.zero);

    expect(await store.exists(keep.sha256), isTrue);
    expect(await store.exists(drop.sha256), isFalse);
    expect(await oldPart.exists(), isFalse);
    expect(await freshPart.exists(), isTrue);
  });

  test('gc non tocca i file appena importati (minAge)', () async {
    final fresh = await store.ingestStream(
      source: Stream.value(_pdf(7)),
      fileName: 'n.pdf',
      maxBytes: 1024,
    );
    await store.gc(<String>{});
    expect(await store.exists(fresh.sha256), isTrue);
  });

  test('wipeAll elimina tutto e lo store resta riutilizzabile', () async {
    final r = await store.ingestStream(
      source: Stream.value(_pdf()),
      fileName: 'a.pdf',
      maxBytes: 1024,
    );
    await store.wipeAll();
    expect(Directory(p.join(tmp.path, 'attachments')).existsSync(), isFalse);
    expect(await store.exists(r.sha256), isFalse);
    final again = await store.ingestStream(
      source: Stream.value(_pdf()),
      fileName: 'a.pdf',
      maxBytes: 1024,
    );
    expect(await store.exists(again.sha256), isTrue);
  });

  // ---- bonifica 2026-12-28: ATT-01/03/07/08/16 ---------------------------

  test('tetto assoluto: clamp e validità dimensione (ATT-01)', () {
    expect(
      clampAttachmentMaxBytes(500 * 1024 * 1024 * 1024),
      kAttachmentAbsoluteMaxBytes,
    );
    expect(clampAttachmentMaxBytes(1024), 1024);
    expect(isValidAttachmentSize(0), isFalse);
    expect(isValidAttachmentSize(-5), isFalse);
    expect(isValidAttachmentSize(kAttachmentAbsoluteMaxBytes), isTrue);
    expect(isValidAttachmentSize(kAttachmentAbsoluteMaxBytes + 1), isFalse);
  });

  test('sanitizeAttachmentFileName: traversal, bidi, riservati, estensione', () {
    // Path traversal ridotto a basename; estensione forzata coerente col MIME.
    expect(
      sanitizeAttachmentFileName(
        '../../etc/fattura.exe',
        mime: 'application/pdf',
      ),
      'fattura.pdf',
    );
    expect(
      sanitizeAttachmentFileName(r'C:\temp\foto.png.exe', mime: 'image/png'),
      'foto.png.png',
    );
    // Override bidirezionale rimosso: niente estensione fingibile.
    expect(
      sanitizeAttachmentFileName(
        'fattura\u202Efdp.exe',
        mime: 'application/pdf',
      ),
      'fattura fdp.pdf'.replaceAll(' ', ''),
    );
    // Caratteri di controllo e vietati Windows.
    expect(sanitizeAttachmentFileName('a\u0001b<c>:d.pdf'), 'ab_c__d.pdf');
    // Nomi riservati Windows neutralizzati, anche con estensione.
    expect(sanitizeAttachmentFileName('CON.pdf'), '_CON.pdf');
    expect(sanitizeAttachmentFileName('nul', mime: 'image/jpeg'), '_nul.jpg');
    expect(sanitizeAttachmentFileName('com1.txt'), '_com1.txt');
    // Punti/spazi finali rimossi; vuoto -> nome neutro con estensione.
    expect(sanitizeAttachmentFileName('nota.pdf...  '), 'nota.pdf');
    expect(
      sanitizeAttachmentFileName('...', mime: 'image/gif'),
      'Senza nome.gif',
    );
    // Estensione già coerente mantenuta (.jpeg per image/jpeg).
    expect(
      sanitizeAttachmentFileName('foto.jpeg', mime: 'image/jpeg'),
      'foto.jpeg',
    );
    // Lunghezza: tetto rune e byte UTF-8, estensione preservata.
    final long = sanitizeAttachmentFileName(
      '${'à' * 300}.pdf',
      mime: 'application/pdf',
    );
    expect(long.endsWith('.pdf'), isTrue);
    expect(long.runes.length, lessThanOrEqualTo(255));
  });

  test('coerenza kind/mime (ATT-03)', () {
    expect(attachmentKindMimeCoherent('pdf', 'application/pdf'), isTrue);
    expect(attachmentKindMimeCoherent('image', 'image/png'), isTrue);
    expect(attachmentKindMimeCoherent('image', 'application/pdf'), isFalse);
    expect(attachmentKindMimeCoherent('pdf', 'image/gif'), isFalse);
    expect(attachmentKindMimeCoherent('video', 'video/mp4'), isFalse);
  });

  test(
    'verifyAndPromotePart rifiuta MIME dichiarato incoerente coi byte',
    () async {
      final bytes = _pdf(50);
      final sha = _sha(bytes);
      final part = await store.partFor(sha);
      await part.parent.create(recursive: true);
      await part.writeAsBytes(bytes);
      await expectLater(
        store.verifyAndPromotePart(
          sha,
          bytes.length,
          expectedMime: 'image/png',
        ),
        throwsA(isA<AttachmentCorruptedException>()),
      );
      expect(await store.exists(sha), isFalse);
      expect(await part.exists(), isFalse);
    },
  );

  test(
    'listAvailableShas ignora file nello shard sbagliato (ATT-08)',
    () async {
      final r = await store.ingestStream(
        source: Stream.value(_pdf()),
        fileName: 'a.pdf',
        maxBytes: 1024,
      );
      final wrongSha = 'ff${'0' * 62}';
      final misplaced = File(p.join(tmp.path, 'attachments', 'aa', wrongSha));
      await misplaced.parent.create(recursive: true);
      await misplaced.writeAsBytes(_pdf());
      final available = await store.listAvailableShas();
      expect(available, contains(r.sha256));
      expect(available, isNot(contains(wrongSha)));
    },
  );

  test('dedupe non si fida di un blob esistente corrotto (ATT-08)', () async {
    final bytes = _pdf(80);
    final sha = _sha(bytes);
    final dest = await store.fileFor(sha);
    await dest.parent.create(recursive: true);
    // Stessa dimensione, contenuto diverso: solo l'hash lo smaschera.
    await dest.writeAsBytes(_pdf(81).sublist(0, bytes.length));
    final r = await store.ingestStream(
      source: Stream.value(bytes),
      fileName: 'a.pdf',
      maxBytes: 4096,
    );
    expect(r.sha256, sha);
    expect(await dest.readAsBytes(), bytes);
  });

  test(
    'symlink piantato come blob: exists falso, ingest lo sostituisce',
    () async {
      final secret = File(p.join(tmp.path, 'segreto.txt'));
      await secret.writeAsString('privato');
      final bytes = _pdf(40);
      final sha = _sha(bytes);
      final dest = await store.fileFor(sha);
      await dest.parent.create(recursive: true);
      await Link(dest.path).create(secret.path);

      expect(await store.exists(sha), isFalse);
      expect(await store.length(sha), isNull);
      expect(await store.listAvailableShas(), isNot(contains(sha)));

      await store.ingestStream(
        source: Stream.value(bytes),
        fileName: 'a.pdf',
        maxBytes: 4096,
      );
      expect(await store.exists(sha), isTrue);
      expect(await dest.readAsBytes(), bytes);
      // Il bersaglio del link non è stato toccato.
      expect(await secret.readAsString(), 'privato');
    },
    skip: Platform.isWindows,
  );

  test('wipeAll con radice symlink elimina solo il link (ATT-07)', () async {
    final elsewhere = Directory(p.join(tmp.path, 'altrove'));
    await elsewhere.create();
    final keep = File(p.join(elsewhere.path, 'importante.txt'));
    await keep.writeAsString('non cancellare');
    await Link(p.join(tmp.path, 'attachments')).create(elsewhere.path);

    // Lo store si rifiuta di usare una radice symlink...
    await expectLater(
      store.exists('a' * 64),
      throwsA(isA<FileSystemException>()),
    );
    // ...e il wipe rimuove il link senza svuotare il bersaglio.
    await store.wipeAll();
    expect(await keep.exists(), isTrue);
    expect(
      await FileSystemEntity.type(
        p.join(tmp.path, 'attachments'),
        followLinks: false,
      ),
      FileSystemEntityType.notFound,
    );
    // Dopo il wipe lo store è di nuovo utilizzabile.
    final r = await store.ingestStream(
      source: Stream.value(_pdf()),
      fileName: 'a.pdf',
      maxBytes: 1024,
    );
    expect(await store.exists(r.sha256), isTrue);
  }, skip: Platform.isWindows);

  test('wipeAll non attraversa symlink interni (ATT-07)', () async {
    final r = await store.ingestStream(
      source: Stream.value(_pdf()),
      fileName: 'a.pdf',
      maxBytes: 1024,
    );
    final elsewhere = Directory(p.join(tmp.path, 'altrove2'));
    await elsewhere.create();
    final keep = File(p.join(elsewhere.path, 'importante.txt'));
    await keep.writeAsString('non cancellare');
    await Link(p.join(tmp.path, 'attachments', 'collegamento'))
        .create(elsewhere.path);

    await store.wipeAll();
    expect(await keep.exists(), isTrue);
    expect(await store.exists(r.sha256), isFalse);
  }, skip: Platform.isWindows);
}
