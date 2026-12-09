import 'dart:io';
import 'dart:isolate';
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
  AttachmentStore({required Future<Directory> Function() rootProvider})
    : _rootProvider = rootProvider;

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

  /// Risolve (e crea, una sola volta) la cartella radice.
  Future<Directory> root() {
    return _root ??= () async {
      try {
        final dir = await _rootProvider();
        await dir.create(recursive: true);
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

  Future<bool> exists(String sha) async {
    if (!isValidSha256(sha)) return false;
    return (await fileFor(sha)).exists();
  }

  Future<int?> length(String sha) async {
    if (!isValidSha256(sha)) return null;
    final f = await fileFor(sha);
    if (!await f.exists()) return null;
    return f.length();
  }

  /// Insieme degli hash presenti nello store (una sola scansione, per la UI:
  /// la lista non fa mai `File.existsSync` nel `build`).
  Future<Set<String>> listAvailableShas() async {
    final result = <String>{};
    final dir = await root();
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final name = p.basename(entity.path);
        if (name.length != 2) continue;
        await for (final f in entity.list(followLinks: false)) {
          if (f is! File) continue;
          final base = p.basename(f.path);
          if (isValidSha256(base)) result.add(base);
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
    final dir = await root();
    final ingestDir = Directory(p.join(dir.path, '.ingest'));
    await ingestDir.create(recursive: true);
    final tmp = File(p.join(ingestDir.path, '${const Uuid().v4()}.tmp'));

    var written = 0;
    final sink = tmp.openWrite();
    try {
      await for (final chunk in source) {
        written += chunk.length;
        if (written > maxBytes) {
          throw AttachmentTooLargeException(maxBytes);
        }
        sink.add(chunk);
        onProgress?.call(written);
      }
      await sink.flush();
      await sink.close();
    } catch (_) {
      try {
        await sink.close();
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
      await dest.parent.create(recursive: true);
      if (await dest.exists()) {
        await _deleteQuietly(tmp); // dedupe: contenuto già presente
      } else {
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
  Future<void> verifyFile(String sha, int expectedSize) async {
    final file = await fileFor(sha);
    await _verifyPath(file, sha, expectedSize);
  }

  /// Verifica il `.part` di un download e, se corretto, lo promuove con un
  /// rename atomico a file definitivo. Se non coincide elimina il `.part` e
  /// lancia [AttachmentCorruptedException].
  Future<void> verifyAndPromotePart(String sha, int expectedSize) async {
    final part = await partFor(sha);
    await _verifyPath(part, sha, expectedSize);
    final dest = await fileFor(sha);
    if (await dest.exists()) {
      await _deleteQuietly(part);
      return;
    }
    await part.rename(dest.path);
  }

  Future<void> _verifyPath(File file, String sha, int expectedSize) async {
    if (!await file.exists()) throw const AttachmentCorruptedException();
    final len = await file.length();
    if (len != expectedSize) {
      await _deleteQuietly(file);
      throw const AttachmentCorruptedException();
    }
    final path = file.path;
    final actual = await Isolate.run(() => _sha256OfFile(path));
    if (actual != sha) {
      await _deleteQuietly(file);
      throw const AttachmentCorruptedException();
    }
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
  Future<void> wipeAll() async {
    try {
      final dir = await root();
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (e) {
      // Anche la sola risoluzione della radice può fallire (es. directory di
      // sistema non disponibile): il cambio account non deve fermarsi.
      debugPrint('AttachmentStore.wipeAll: ${e.runtimeType}');
    }
    // Ricrea la radice alla prossima richiesta.
    _root = null;
    _resolvedRootPath = null;
  }

  Future<Uint8List> _readHead(File file, int n) async {
    final raf = await file.open();
    try {
      return await raf.read(n);
    } finally {
      await raf.close();
    }
  }

  Future<void> _deleteQuietly(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } catch (e) {
      debugPrint('AttachmentStore: eliminazione ignorata (${e.runtimeType})');
    }
  }
}
