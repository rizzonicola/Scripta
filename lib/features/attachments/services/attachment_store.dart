import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../attachment_constants.dart';
import '../models/attachment_model.dart';
import 'attachment_exceptions.dart';

/// Esito di un'importazione nello store.
class IngestResult {
  final String sha256;
  final int sizeBytes;
  final String mime;
  final AttachmentKind kind;

  const IngestResult({
    required this.sha256,
    required this.sizeBytes,
    required this.mime,
    required this.kind,
  });
}

final RegExp _shaPattern = RegExp(r'^[0-9a-f]{64}$');

/// Vero se [s] è un SHA-256 esadecimale MINUSCOLO di 64 caratteri: l'unico
/// valore che può entrare in un percorso dello store (il nome file scelto
/// dall'utente non viene mai usato per costruire percorsi).
bool isValidSha256(String s) => _shaPattern.hasMatch(s);

/// [s] se valido, altrimenti `null`.
String? validSha(String s) => isValidSha256(s) ? s : null;

/// Riconosce il tipo dai primi byte (contratto §4.6): ignora del tutto
/// estensione e Content-Type. `null` = formato non ammesso.
String? sniffMime(Uint8List head) {
  bool startsWith(List<int> sig, [int offset = 0]) {
    if (head.length < offset + sig.length) return false;
    for (var i = 0; i < sig.length; i++) {
      if (head[offset + i] != sig[i]) return false;
    }
    return true;
  }

  // `%PDF-` entro i primi 1024 byte.
  const pdfSig = [0x25, 0x50, 0x44, 0x46, 0x2D];
  final limit = head.length < 1024 ? head.length : 1024;
  for (var i = 0; i + pdfSig.length <= limit; i++) {
    var match = true;
    for (var j = 0; j < pdfSig.length; j++) {
      if (head[i + j] != pdfSig[j]) {
        match = false;
        break;
      }
    }
    if (match) return 'application/pdf';
  }
  if (startsWith(const [0xFF, 0xD8, 0xFF])) return 'image/jpeg';
  if (startsWith(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) {
    return 'image/png';
  }
  if (startsWith(const [0x47, 0x49, 0x46, 0x38, 0x37, 0x61]) ||
      startsWith(const [0x47, 0x49, 0x46, 0x38, 0x39, 0x61])) {
    return 'image/gif';
  }
  // RIFF .... WEBP
  if (startsWith(const [0x52, 0x49, 0x46, 0x46]) &&
      startsWith(const [0x57, 0x45, 0x42, 0x50], 8)) {
    return 'image/webp';
  }
  return null;
}

/// Tetto ASSOLUTO locale per un singolo allegato (ATT-01): vale anche se il
/// server annuncia un `max_file_bytes` più alto o se una riga remota dichiara
/// un `size_bytes` enorme. È volutamente generoso (1 GiB, dieci volte il
/// fallback del contratto) per non rompere file legittimi su server che li
/// consentono, ma impedisce che un metadato ostile riempia il disco.
const int kAttachmentAbsoluteMaxBytes = 1024 * 1024 * 1024;

/// [value] ricondotto entro il tetto assoluto; valori non positivi restano
/// tali (il chiamante li tratta come metadati non validi).
int clampAttachmentMaxBytes(int value) =>
    math.min(value, kAttachmentAbsoluteMaxBytes);

/// Vero se [sizeBytes] è una dimensione plausibile per un allegato:
/// positiva e non oltre il tetto assoluto locale.
bool isValidAttachmentSize(int sizeBytes) =>
    sizeBytes > 0 && sizeBytes <= kAttachmentAbsoluteMaxBytes;

/// Estensione canonica per ciascun MIME ammesso (per "Salva una copia").
const Map<String, String> _canonicalExtensionForMime = {
  'application/pdf': 'pdf',
  'image/jpeg': 'jpg',
  'image/png': 'png',
  'image/webp': 'webp',
  'image/gif': 'gif',
};

/// Vero se [kind] (valore wire `pdf`/`image`) e [mime] sono ammessi e
/// coerenti tra loro (ATT-03). La coerenza col CONTENUTO si verifica con
/// [sniffMime] sui byte, mai fidandosi di questi metadati.
bool attachmentKindMimeCoherent(String kind, String mime) {
  final expected = kindForMime(mime);
  return expected != null && expected.toWire() == kind;
}

final RegExp _windowsReservedName = RegExp(
  r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$',
  caseSensitive: false,
);

bool _isUnsafeNameRune(int r) {
  // Controllo C0/C1 e DEL.
  if (r < 0x20 || (r >= 0x7F && r <= 0x9F)) return true;
  // Override/isolati bidirezionali e marchi direzionali: possono far
  // sembrare un'estensione diversa da quella reale (spoofing in UI e su
  // disco).
  if (r >= 0x202A && r <= 0x202E) return true;
  if (r >= 0x2066 && r <= 0x2069) return true;
  if (r == 0x200E || r == 0x200F || r == 0x061C) return true;
  // Zero-width e BOM: invisibili, utili solo a confondere.
  if (r >= 0x200B && r <= 0x200D) return true;
  if (r == 0xFEFF) return true;
  return false;
}

/// Nome sicuro da mostrare in UI e da proporre a "Salva una copia" per un
/// allegato il cui nome può arrivare da un altro client/server (ATT-03/16).
///
/// - riduce a basename (niente separatori `/` o `\`: mai path traversal);
/// - rimuove caratteri di controllo, override bidirezionali e zero-width;
/// - sostituisce i caratteri vietati da Windows (`< > : " | ? *`);
/// - neutralizza i nomi riservati Windows (CON, PRN, AUX, NUL, COM1-9,
///   LPT1-9) e i punti/spazi finali;
/// - tronca a [kAttachmentMaxNameLength] rune e a 255 byte UTF-8;
/// - se [mime] è un MIME ammesso, forza un'estensione coerente con esso:
///   un PDF chiamato `fattura.exe` (o senza estensione) viene salvato come
///   PDF, così il sistema operativo non lo tratta come altro tipo.
///
/// Non modifica la riga nel DB: è sanificazione di presentazione/salvataggio,
/// così non genera push di sync a sorpresa per righe già sincronizzate.
String sanitizeAttachmentFileName(String raw, {String? mime}) {
  var name = raw.replaceAll('\\', '/');
  name = name.substring(name.lastIndexOf('/') + 1);
  final cleaned = StringBuffer();
  for (final rune in name.runes) {
    if (_isUnsafeNameRune(rune)) continue;
    final ch = String.fromCharCode(rune);
    cleaned.write('<>:"|?*'.contains(ch) ? '_' : ch);
  }
  name = cleaned.toString().trim();
  // Punti e spazi finali: Windows li rimuove in silenzio, cambiando il nome
  // effettivo (e potenzialmente l'estensione percepita).
  while (name.endsWith('.') || name.endsWith(' ')) {
    name = name.substring(0, name.length - 1);
  }

  final canonicalExt = mime == null ? null : _canonicalExtensionForMime[mime];
  var stem = name;
  var extension = '';
  final dot = name.lastIndexOf('.');
  if (dot > 0 || (dot == 0 && canonicalExt != null)) {
    // `.pdf` da solo non è un nome: stem vuoto, poi sostituito sotto.
    stem = name.substring(0, dot);
    extension = name.substring(dot + 1);
  }
  // Un'estensione lunghissima non deve sfondare i tetti di lunghezza.
  if (extension.runes.length > 32) {
    extension = String.fromCharCodes(extension.runes.take(32));
  }
  if (canonicalExt != null) {
    // Mantiene un'estensione già coerente col MIME (es. `.jpeg` per
    // image/jpeg); altrimenti la sostituisce con quella canonica. Un nome
    // come `fattura.pdf.exe` diventa `fattura.pdf.pdf`: brutto ma onesto.
    if (mimeForFileName(name) != mime) {
      extension = canonicalExt;
    }
  }
  // Il controllo sui nomi riservati vale per lo stem prima del primo punto
  // (`CON.txt` è riservato quanto `CON`).
  final firstDot = stem.indexOf('.');
  final reservedStem = firstDot >= 0 ? stem.substring(0, firstDot) : stem;
  if (_windowsReservedName.hasMatch(reservedStem.trim())) {
    stem = '_$stem';
  }
  if (stem.trim().isEmpty) stem = 'Senza nome';

  final suffix = extension.isEmpty ? '' : '.$extension';
  // Tronca lo stem rispettando sia il tetto in rune sia quello in byte
  // UTF-8 (255 byte è il limite dei filesystem comuni), preservando
  // l'estensione.
  final maxStemRunes = math.max(
    1,
    kAttachmentMaxNameLength - suffix.runes.length,
  );
  var runes = stem.runes.toList();
  if (runes.length > maxStemRunes) runes = runes.take(maxStemRunes).toList();
  stem = String.fromCharCodes(runes);
  while (utf8.encode('$stem$suffix').length > 255 && stem.isNotEmpty) {
    final r = stem.runes.toList()..removeLast();
    stem = String.fromCharCodes(r);
  }
  if (stem.trim().isEmpty) stem = 'Senza nome';
  return '$stem$suffix';
}

/// Nome da mostrare in UI per un allegato (ATT-16): stessa sanificazione di
/// [sanitizeAttachmentFileName] senza forzare l'estensione, così lista,
/// dialoghi e semantics non mostrano mai controllo/bidi grezzi.
String attachmentDisplayName(String raw) => sanitizeAttachmentFileName(raw);

/// Sopra questa dimensione "Salva una copia" deve chiedere conferma
/// esplicita prima di caricare il file in memoria (ATT-09), decidendo sulla
/// lunghezza reale su disco e non sul `size_bytes` dichiarato.
const int kAttachmentSaveCopyConfirmBytes = 50 * 1024 * 1024;

/// Calcola lo SHA-256 (esadecimale minuscolo) di un file in streaming.
/// Top-level perché eseguita in un isolate (`Isolate.run`): un file da
/// 100 MiB non blocca mai il thread della UI né viene caricato in RAM.
Future<String> _sha256OfFile(String path) async {
  final digest = await sha256.bind(File(path).openRead()).first;
  return digest.toString();
}

/// Store dei file degli allegati su file system.
///
/// Layout: `<root>/<sha[0:2]>/<sha>` (file definitivo), `<sha>.part`
/// (download in corso), `<root>/.ingest/<uuid>.tmp` (importazione in corso).
/// Nessuna dipendenza da Riverpod: pura I/O, testabile con una cartella
/// temporanea. Lo stato "scaricato" è l'esistenza del file: verificato alla
/// scrittura (hash) e mai ricalcolato a ogni apertura.
class AttachmentStore {
  AttachmentStore({required this._rootProvider});

  /// Radice di produzione: `<ApplicationSupport>/attachments`.
  factory AttachmentStore.defaultRoot() => AttachmentStore(
    rootProvider: () async {
      final base = await getApplicationSupportDirectory();
      return Directory(p.join(base.path, 'attachments'));
    },
  );

  final Future<Directory> Function() _rootProvider;
  Future<Directory>? _root;
  String? _resolvedRootPath;

  /// Tipo dell'entità SENZA seguire i symlink (`lstat`): è il controllo che
  /// impedisce a un link piantato nello store di dirottare letture,
  /// scritture e cancellazioni fuori dalla radice (ATT-07).
  static Future<FileSystemEntityType> _typeNoFollow(String path) =>
      FileSystemEntity.type(path, followLinks: false);

  static Future<bool> _isLink(String path) async =>
      await _typeNoFollow(path) == FileSystemEntityType.link;

  /// Risolve (e crea, una sola volta) la cartella radice.
  ///
  /// Se la radice stessa è un symlink ci si ferma (fail-closed): seguirla
  /// significherebbe scrivere/cancellare ricorsivamente in una cartella
  /// scelta da chi ha piantato il link. Gli antenati possono invece essere
  /// symlink (es. `/var` su macOS): si controlla solo l'ultimo componente.
  Future<Directory> root() {
    return _root ??= () async {
      try {
        final dir = await _rootProvider();
        if (await _isLink(dir.path)) {
          throw FileSystemException(
            'La cartella degli allegati è un collegamento simbolico',
            dir.path,
          );
        }
        await dir.create(recursive: true);
        if (await _isLink(dir.path)) {
          throw FileSystemException(
            'La cartella degli allegati è un collegamento simbolico',
            dir.path,
          );
        }
        _resolvedRootPath = dir.path;
        return dir;
      } catch (_) {
        // Un errore transitorio non deve restare in cache per sempre.
        _root = null;
        rethrow;
      }
    }();
  }

  /// Come [fileFor], ma SINCRONO: valido solo dopo che la radice è stata
  /// risolta (es. dopo `listAvailableShas`). Serve alla UI per costruire un
  /// `File` senza I/O nel `build`; `null` se la radice non è ancora nota o lo
  /// sha non è valido.
  File? fileForIfResolved(String sha) {
    final root = _resolvedRootPath;
    if (root == null || !isValidSha256(sha)) return null;
    return File(p.join(root, sha.substring(0, 2), sha));
  }

  Future<File> fileFor(String sha) async {
    if (!isValidSha256(sha)) throw const AttachmentInvalidShaException();
    final dir = await root();
    return File(p.join(dir.path, sha.substring(0, 2), sha));
  }

  Future<File> partFor(String sha) async {
    if (!isValidSha256(sha)) throw const AttachmentInvalidShaException();
    final dir = await root();
    return File(p.join(dir.path, sha.substring(0, 2), '$sha.part'));
  }

  /// Crea (se serve) la cartella shard di [sha] e la restituisce, rifiutando
  /// uno shard che sia un symlink (ATT-07): chi scrive un `.part` o promuove
  /// un blob deve passare da qui, non creare la cartella alla cieca.
  Future<Directory> ensureShardDir(String sha) async {
    final file = await fileFor(sha);
    final shard = file.parent;
    if (await _isLink(shard.path)) {
      throw FileSystemException(
        'La cartella dello store è un collegamento simbolico',
        shard.path,
      );
    }
    await shard.create(recursive: true);
    if (await _isLink(shard.path)) {
      throw FileSystemException(
        'La cartella dello store è un collegamento simbolico',
        shard.path,
      );
    }
    return shard;
  }

  /// MIME sniffato dalla testa del blob già nello store; `null` se il blob
  /// manca, è un symlink o la firma non è riconosciuta. Serve a non fidarsi
  /// del MIME dichiarato prima di upload/viewer (ATT-03/08).
  Future<String?> sniffStoredMime(String sha) async {
    if (!await exists(sha)) return null;
    final file = await fileFor(sha);
    try {
      return sniffMime(await _readHead(file, 1024));
    } catch (_) {
      return null;
    }
  }

  /// Un blob è "presente" solo se shard e file sono entità reali, non
  /// symlink verso altrove (ATT-07): un link viene trattato come assente,
  /// così viewer/export/upload non leggono mai il suo bersaglio.
  Future<bool> exists(String sha) async {
    if (!isValidSha256(sha)) return false;
    final f = await fileFor(sha);
    if (await _isLink(f.parent.path) || await _isLink(f.path)) return false;
    return f.exists();
  }

  Future<int?> length(String sha) async {
    if (!isValidSha256(sha)) return null;
    final f = await fileFor(sha);
    if (await _isLink(f.parent.path) || await _isLink(f.path)) return null;
    if (!await f.exists()) return null;
    return f.length();
  }

  /// Insieme degli hash presenti nello store (una sola scansione, per la UI:
  /// la lista non fa mai `File.existsSync` nel `build`).
  Future<Set<String>> listAvailableShas() async {
    final result = <String>{};
    try {
      // Anche root() dentro il try (R-18): una radice symlink (fail-closed)
      // deve dare elenco vuoto, non propagare l'eccezione a ogni refresh UI.
      final dir = await root();
      await for (final entity in dir.list(followLinks: false)) {
        // Con followLinks: false un symlink non è né Directory né File:
        // shard e blob collegati restano fuori dall'elenco (ATT-07).
        if (entity is! Directory) continue;
        final shard = p.basename(entity.path);
        if (shard.length != 2) continue;
        await for (final f in entity.list(followLinks: false)) {
          if (f is! File) continue;
          final base = p.basename(f.path);
          // Coerenza shard↔sha (ATT-08): un file nello shard sbagliato non
          // è raggiungibile da fileFor e non deve risultare disponibile.
          if (isValidSha256(base) && base.startsWith(shard)) result.add(base);
        }
      }
    } catch (e) {
      debugPrint('AttachmentStore.listAvailableShas: ${e.runtimeType}');
    }
    return result;
  }

  /// Importa un flusso di byte nello store.
  ///
  /// Scrive in `.ingest/<uuid>.tmp` contando i byte (oltre [maxBytes] ⇒
  /// elimina e lancia [AttachmentTooLargeException]), controlla la firma dei
  /// primi byte (deve coincidere con l'estensione di [fileName]), calcola lo
  /// SHA-256 in un isolate e sposta il file in `fileFor(sha)` (se esiste già,
  /// scarta il temporaneo: dedupe).
  Future<IngestResult> ingestStream({
    required Stream<List<int>> source,
    required String fileName,
    required int maxBytes,
    void Function(int bytes)? onProgress,
  }) async {
    // Il tetto del chiamante (config server inclusa) non supera mai quello
    // assoluto locale (ATT-01/10).
    final effectiveMax = clampAttachmentMaxBytes(maxBytes);
    if (effectiveMax <= 0) throw AttachmentTooLargeException(maxBytes);
    final dir = await root();
    final ingestDir = Directory(p.join(dir.path, '.ingest'));
    if (await _isLink(ingestDir.path)) {
      throw FileSystemException(
        'La cartella temporanea degli allegati è un collegamento simbolico',
        ingestDir.path,
      );
    }
    await ingestDir.create(recursive: true);
    final tmp = File(p.join(ingestDir.path, '${const Uuid().v4()}.tmp'));

    var written = 0;
    // RandomAccessFile con scritture attese: backpressure reale (ATT-15) e
    // flush() = fsync prima del rename (ATT-08), a differenza di IOSink.
    final raf = await tmp.open(mode: FileMode.write);
    try {
      await for (final chunk in source) {
        written += chunk.length;
        if (written > effectiveMax) {
          throw AttachmentTooLargeException(effectiveMax);
        }
        await raf.writeFrom(chunk);
        onProgress?.call(written);
      }
      await raf.flush();
      await raf.close();
    } catch (_) {
      try {
        await raf.close();
      } catch (_) {
        // Già chiuso o in errore: si procede alla pulizia.
      }
      await _deleteQuietly(tmp);
      rethrow;
    }

    try {
      if (written == 0) throw const AttachmentUnsupportedException();

      final head = await _readHead(tmp, 1024);
      final sniffed = sniffMime(head);
      final byName = mimeForFileName(fileName);
      if (sniffed == null || byName == null || sniffed != byName) {
        throw const AttachmentUnsupportedException();
      }
      final kind = kindForMime(sniffed);
      if (kind == null) throw const AttachmentUnsupportedException();

      final path = tmp.path;
      final sha = await Isolate.run(() => _sha256OfFile(path));

      final dest = await fileFor(sha);
      if (await _isLink(dest.parent.path)) {
        throw FileSystemException(
          'La cartella dello store è un collegamento simbolico',
          dest.parent.path,
        );
      }
      await dest.parent.create(recursive: true);
      // Dedupe solo dopo aver verificato il blob esistente (ATT-07/08): un
      // symlink viene rimosso (mai seguito), un file troncato o con hash
      // diverso viene sostituito dal temporaneo appena verificato.
      final destType = await _typeNoFollow(dest.path);
      if (destType == FileSystemEntityType.link) {
        await Link(dest.path).delete();
        await tmp.rename(dest.path);
      } else if (destType == FileSystemEntityType.file &&
          await _isIntact(dest, sha, written)) {
        await _deleteQuietly(tmp); // dedupe: contenuto già presente e integro
      } else {
        if (destType != FileSystemEntityType.notFound) {
          await _deleteQuietly(dest);
        }
        await tmp.rename(dest.path);
      }
      return IngestResult(
        sha256: sha,
        sizeBytes: written,
        mime: sniffed,
        kind: kind,
      );
    } catch (_) {
      await _deleteQuietly(tmp);
      rethrow;
    }
  }

  /// Importa un file locale (vedi [ingestStream]).
  Future<IngestResult> ingestFile(
    File file, {
    String? fileName,
    required int maxBytes,
    void Function(int bytes)? onProgress,
  }) {
    return ingestStream(
      source: file.openRead(),
      fileName: fileName ?? p.basename(file.path),
      maxBytes: maxBytes,
      onProgress: onProgress,
    );
  }

  /// Verifica un file DEFINITIVO già nello store (lunghezza + hash in
  /// isolate). Se non coincide lo elimina e lancia
  /// [AttachmentCorruptedException].
  Future<void> verifyFile(
    String sha,
    int expectedSize, {
    String? expectedMime,
  }) async {
    final file = await fileFor(sha);
    await _verifyPath(file, sha, expectedSize, expectedMime: expectedMime);
  }

  /// Verifica il `.part` di un download e, se corretto, lo promuove con un
  /// rename atomico a file definitivo. Se non coincide elimina il `.part` e
  /// lancia [AttachmentCorruptedException].
  ///
  /// Se [expectedMime] è noto, la testa del file viene anche ri-sniffata
  /// (ATT-03): hash e dimensione corretti non bastano se i byte sono di un
  /// altro tipo rispetto al MIME dichiarato dalla riga remota, perché è il
  /// MIME a scegliere il decoder nel viewer.
  Future<void> verifyAndPromotePart(
    String sha,
    int expectedSize, {
    String? expectedMime,
  }) async {
    final part = await partFor(sha);
    await _verifyPath(part, sha, expectedSize, expectedMime: expectedMime);
    final dest = await fileFor(sha);
    if (await _isLink(dest.parent.path)) {
      throw FileSystemException(
        'La cartella dello store è un collegamento simbolico',
        dest.parent.path,
      );
    }
    await dest.parent.create(recursive: true);
    final destType = await _typeNoFollow(dest.path);
    if (destType == FileSystemEntityType.link) {
      // Mai fidarsi del bersaglio di un link piantato (ATT-07): si rimuove
      // il link e si promuove il `.part` verificato.
      await Link(dest.path).delete();
    } else if (destType == FileSystemEntityType.file) {
      if (await _isIntact(
        dest,
        sha,
        expectedSize,
        expectedMime: expectedMime,
      )) {
        await _deleteQuietly(part);
        return;
      }
      // Blob esistente ma non integro (ATT-08): il `.part` verificato lo
      // sostituisce invece di essere scartato.
      await _deleteQuietly(dest);
    } else if (destType != FileSystemEntityType.notFound) {
      await _deleteQuietly(dest);
    }
    await part.rename(dest.path);
  }

  /// Vero se [file] è un file regolare (non un symlink) con dimensione,
  /// hash ed eventuale firma MIME coerenti. Non elimina nulla.
  Future<bool> _isIntact(
    File file,
    String sha,
    int expectedSize, {
    String? expectedMime,
  }) async {
    if (await _typeNoFollow(file.path) != FileSystemEntityType.file) {
      return false;
    }
    if (await file.length() != expectedSize) return false;
    if (expectedMime != null) {
      final head = await _readHead(file, 1024);
      if (sniffMime(head) != expectedMime) return false;
    }
    final path = file.path;
    final actual = await Isolate.run(() => _sha256OfFile(path));
    return actual == sha;
  }

  Future<void> _verifyPath(
    File file,
    String sha,
    int expectedSize, {
    String? expectedMime,
  }) async {
    if (await _isIntact(file, sha, expectedSize, expectedMime: expectedMime)) {
      return;
    }
    // Elimina il file (o il solo link, mai il suo bersaglio) così un
    // contenuto non integro non resta a fingere di essere il blob.
    await _deleteQuietly(file);
    throw const AttachmentCorruptedException();
  }

  /// Elimina i file il cui hash non è in [shasInUse] e i `.part`/`.tmp` più
  /// vecchi di 24 h. Gli errori sui singoli file sono ignorati (log).
  ///
  /// I file definitivi più recenti di [minAge] non si toccano mai: un file
  /// appena importato non ha ancora la riga nel DB (finestra fra `ingest` e
  /// `insert`) e una GC concorrente lo cancellerebbe.
  Future<void> gc(
    Set<String> shasInUse, {
    Duration minAge = const Duration(hours: 1),
  }) async {
    final dir = await root();
    final cutoff = DateTime.now().subtract(const Duration(hours: 24));
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! Directory) continue;
        await for (final f in entity.list(followLinks: false)) {
          if (f is! File) continue;
          final base = p.basename(f.path);
          try {
            if (isValidSha256(base)) {
              if (!shasInUse.contains(base) &&
                  DateTime.now().difference(await f.lastModified()) >= minAge) {
                await f.delete();
              }
            } else if (base.endsWith('.part') || base.endsWith('.tmp')) {
              if ((await f.lastModified()).isBefore(cutoff)) await f.delete();
            }
          } catch (e) {
            debugPrint('AttachmentStore.gc: file ignorato (${e.runtimeType})');
          }
        }
      }
    } catch (e) {
      debugPrint('AttachmentStore.gc: scansione interrotta (${e.runtimeType})');
    }
  }

  /// Elimina l'intera radice (cambio account: privacy).
  ///
  /// Non segue MAI i symlink (ATT-07): se la radice è un link si elimina il
  /// solo link, non il contenuto del bersaglio; dentro l'albero i link
  /// vengono rimossi senza attraversarli. Nota: se la radice era un link, i
  /// dati nel bersaglio restano sul disco — è il prezzo per non cancellare
  /// ricorsivamente una cartella arbitraria.
  Future<void> wipeAll() async {
    try {
      final dir = await _rootProvider();
      final type = await _typeNoFollow(dir.path);
      if (type == FileSystemEntityType.link) {
        await Link(dir.path).delete();
      } else if (type == FileSystemEntityType.directory) {
        await _deleteTreeNoFollow(dir);
      } else if (type != FileSystemEntityType.notFound) {
        await _deleteQuietly(File(dir.path));
      }
    } catch (e) {
      // Anche la sola risoluzione della radice può fallire (es. directory di
      // sistema non disponibile): il cambio account non deve fermarsi.
      debugPrint('AttachmentStore.wipeAll: ${e.runtimeType}');
    }
    // Ricrea la radice alla prossima richiesta.
    _root = null;
    _resolvedRootPath = null;
  }

  Future<void> _deleteTreeNoFollow(Directory dir) async {
    await for (final entity in dir.list(followLinks: false)) {
      final type = await _typeNoFollow(entity.path);
      if (type == FileSystemEntityType.directory) {
        await _deleteTreeNoFollow(Directory(entity.path));
      } else if (type == FileSystemEntityType.link) {
        await Link(entity.path).delete();
      } else if (type != FileSystemEntityType.notFound) {
        await File(entity.path).delete();
      }
    }
    await dir.delete();
  }

  Future<Uint8List> _readHead(File file, int n) async {
    final raf = await file.open();
    try {
      return await raf.read(n);
    } finally {
      await raf.close();
    }
  }

  /// Elimina [f] se esiste come file o come symlink (in quel caso rimuove il
  /// solo link, mai il bersaglio; un link rotto viene rimosso comunque).
  /// Una directory VUOTA col nome del blob viene rimossa (R-18), altrimenti
  /// quel sha resterebbe bloccato a ogni tentativo; una non vuota resta e
  /// il rename successivo fallirà in modo visibile.
  Future<void> _deleteQuietly(File f) async {
    try {
      final type = await _typeNoFollow(f.path);
      if (type == FileSystemEntityType.link) {
        await Link(f.path).delete();
      } else if (type == FileSystemEntityType.file) {
        await f.delete();
      } else if (type == FileSystemEntityType.directory) {
        await Directory(f.path).delete(); // non ricorsivo: solo se vuota
      }
    } catch (e) {
      debugPrint('AttachmentStore: eliminazione ignorata (${e.runtimeType})');
    }
  }
}
