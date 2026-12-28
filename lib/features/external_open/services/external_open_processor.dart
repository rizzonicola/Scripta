import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../../attachments/attachment_constants.dart';
import '../../attachments/services/attachment_ingestor.dart';
import '../../folders/models/external_open_destination.dart';
import '../../folders/providers/folder_provider.dart';
import '../../notes/providers/notes_provider.dart';
import '../../../core/services/external_open_service.dart';
import '../../import/services/import_parser.dart';
import '../../import/services/import_service.dart';

/// Esito di un'apertura esterna (una o più voci, anche eterogenee).
///
/// [ignoredPaths] contiene file con estensione non supportata (es. un PDF
/// trascinato per errore), mentre [failedPaths] contiene voci che sembravano
/// apribili ma non lo erano (file illeggibile, troppo grande, cartella con
/// errori...). La separazione serve alla UI per distinguere "formato non
/// supportato" da "apertura fallita".
class ExternalOpenOutcome {
  final int openedFiles;
  final int importedNotes;
  final int importedFolders;
  final int openedFolders;

  /// File PDF/immagine aggiunti come ALLEGATI (non come note).
  final int attachedFiles;
  final List<String> ignoredPaths;
  final List<String> failedPaths;

  const ExternalOpenOutcome({
    this.openedFiles = 0,
    this.importedNotes = 0,
    this.importedFolders = 0,
    this.openedFolders = 0,
    this.attachedFiles = 0,
    this.ignoredPaths = const <String>[],
    this.failedPaths = const <String>[],
  });
}

/// Chiede all'utente dove aprire una voce esterna e restituisce la
/// destinazione scelta, oppure `null` se annulla.
typedef ExternalOpenDestinationPicker =
    Future<ExternalOpenDestination?> Function(String targetName);

/// Conferma esplicita per un symlink il cui bersaglio è fuori dalla cartella
/// che contiene il link (ATT-02). Riceve percorso del link e percorso
/// risolto da mostrare all'utente; `true` = leggi comunque il bersaglio.
typedef ExternalOpenSymlinkConfirmation = Future<bool> Function(
  String linkPath,
  String resolvedPath,
);

/// Trasforma percorsi e cartelle ricevuti dall'esterno in note dell'app.
///
/// - un FILE `.md`/`.markdown`/`.txt` diventa UNA nuova nota, con le stesse
///   regole di titolo/contenuto dell'importazione (vedi `parseNoteFile`), e
///   viene inserito nella cartella scelta tramite [chooseFileDestination]
///   oppure in [defaultFileFolderId];
/// - una CARTELLA viene importata ricorsivamente con `ImportService`, quindi
///   conserva la struttura delle sottocartelle e non modifica note esistenti;
///   la cartella stessa viene ricreata (con il suo nome) sotto la
///   destinazione scelta tramite [chooseFolderDestination];
/// - ogni voce è indipendente: un file illeggibile non impedisce di aprire gli
///   altri della stessa operazione.
///
/// Sicurezza (ATT-02/05/13, R-02/R-07):
/// - i symlink non vengono mai seguiti in silenzio verso fuori dalla
///   cartella che li contiene: serve [confirmSymlinkTarget], oppure un
///   picker di destinazione a cui viene mostrato il percorso risolto (la
///   scelta della destinazione vale come conferma informata); senza né
///   l'uno né l'altro — es. drag & drop — il link viene rifiutato.
///   L'esenzione senza conferma vale solo se il bersaglio sta nella
///   STESSA cartella del link e quella cartella non è la home o la root
///   (un link in home verso `~/Documenti/...` non è "locale");
/// - anche un symlink ANTENATO (es. `pacchetto/a/nota.md` con `a` link a
///   una cartella privata) passa dal gate: il percorso canonico completo
///   viene confrontato con quello logico scelto. Fanno eccezione i
///   redirect interni allo stesso albero e gli alias di sistema/home
///   (es. `/tmp`→`/private/tmp` su macOS, home a sua volta symlink),
///   altrimenti ogni apertura da quelle posizioni chiederebbe conferma;
/// - tetti cumulativi per operazione su numero di file e byte totali
///   (note + allegati + cartelle), allineati al cap Android di 256 MiB,
///   applicati PRIMA del lavoro costoso: pre-scansione delle cartelle e
///   budget residuo passato all'ingestor degli allegati;
/// - la lettura delle note è limitata in streaming, mai integrale senza
///   tetto, così un file che cresce tra controllo e lettura non può
///   esaurire la memoria.
class ExternalOpenProcessor {
  ExternalOpenProcessor._();

  /// Byte totali massimi per una singola operazione di apertura esterna
  /// (allineato a `MAX_EXTERNAL_OPEN_BYTES` del lato Android).
  static const int maxExternalOpenTotalBytes = 256 * 1024 * 1024;

  /// File massimi per operazione (note + allegati + note da cartelle),
  /// allineato al tetto dell'import.
  static const int maxExternalOpenFiles = ImportService.maxImportedFiles;

  /// [chooseFolderDestination] e [chooseFileDestination] sono separati perché
  /// le due sorgenti hanno esigenze diverse:
  ///  * una cartella importata deve ricreare il proprio albero sotto una
  ///    destinazione scelta (percorso di nomi);
  ///  * un file aperto da "Apri con Scripta" chiede la cartella, mentre un
  ///    file trascinato sulla finestra va nella cartella attualmente
  ///    selezionata nell'app tramite [defaultFileFolderId], senza dialog.
  ///
  /// Senza callback la cartella usa la radice e il file usa
  /// [defaultFileFolderId] (che può essere `null`, cioè la cartella radice).
  static Future<ExternalOpenOutcome> openPaths(
    Iterable<String> rawPaths, {
    required NotesNotifier notes,
    required FolderNotifier folders,
    ExternalOpenDestinationPicker? chooseFolderDestination,
    ExternalOpenDestinationPicker? chooseFileDestination,
    ExternalOpenSymlinkConfirmation? confirmSymlinkTarget,
    String? defaultFileFolderId,
    // Senza di esso PDF e immagini restano "non supportati" come prima.
    AttachmentIngestor? attachments,
    int maxTotalBytes = maxExternalOpenTotalBytes,
    int maxFiles = maxExternalOpenFiles,
  }) async {
    var openedFiles = 0;
    var importedNotes = 0;
    var importedFolders = 0;
    var openedFolders = 0;
    var attachedFiles = 0;
    var totalBytes = 0;
    var examined = 0;
    final ignored = <String>[];
    final failed = <String>[];
    final seen = <String>{};

    int importedCount() => openedFiles + attachedFiles + importedNotes;

    for (final raw in rawPaths) {
      final path = ExternalOpenService.normalizeOpenTarget(raw);
      if (path == null || !seen.add(path)) continue;
      examined++;
      if (examined > maxFiles || importedCount() >= maxFiles) {
        failed.add(path);
        continue;
      }

      // lstat: un symlink va riconosciuto come tale, non seguito alla cieca.
      final FileSystemEntityType linkType;
      try {
        linkType = await FileSystemEntity.type(path, followLinks: false);
      } catch (_) {
        failed.add(path);
        continue;
      }

      // Percorso canonico completo (R-02): risolve anche i symlink
      // ANTENATI, non solo l'ultimo componente. Un percorso inesistente o
      // un link rotto falliscono qui, come prima.
      final String canonical;
      try {
        canonical = await File(path).resolveSymbolicLinks();
      } catch (_) {
        failed.add(path);
        continue;
      }
      final ancestorEscapes = await _ancestorEscapes(path);

      var effectivePath = path;
      var needsSymlinkConfirmation = ancestorEscapes;
      final FileSystemEntityType type;
      if (linkType == FileSystemEntityType.link) {
        if (!seen.add(canonical)) continue;
        effectivePath = canonical;
        needsSymlinkConfirmation =
            ancestorEscapes ||
            !await _isSameDirectoryTarget(path, canonical);
        try {
          type = await FileSystemEntity.type(canonical, followLinks: false);
        } catch (_) {
          failed.add(path);
          continue;
        }
      } else {
        type = linkType;
        if (ancestorEscapes) {
          // Il contenuto reale sta altrove rispetto al percorso scelto:
          // si legge (se confermato) e si mostra il percorso canonico.
          if (!seen.add(canonical)) continue;
          effectivePath = canonical;
        }
      }

      // Gate symlink (ATT-02). Restituisce:
      //  0 = procedi, 1 = annullato dall'utente (silenzio),
      //  2 = rifiutato perché nessuno può confermare (errore visibile).
      // [pickerWillShow] indica che un picker di destinazione mostrerà il
      // percorso risolto: in quel caso la conferma è incorporata nella
      // scelta e qui non serve altro.
      Future<int> symlinkGate({required bool pickerWillShow}) async {
        if (!needsSymlinkConfirmation) return 0;
        if (confirmSymlinkTarget != null) {
          final ok = await confirmSymlinkTarget(path, effectivePath);
          return ok ? 0 : 1;
        }
        return pickerWillShow ? 0 : 2;
      }

      String pickerName(String displayName) =>
          needsSymlinkConfirmation && confirmSymlinkTarget == null
          ? '$displayName → $effectivePath'
          : displayName;

      if (type == FileSystemEntityType.directory) {
        if (totalBytes >= maxTotalBytes) {
          failed.add(path);
          continue;
        }
        final gate = await symlinkGate(
          pickerWillShow: chooseFolderDestination != null,
        );
        if (gate == 1) continue;
        if (gate == 2) {
          failed.add(path);
          continue;
        }
        final folderName = _importedFolderName(path);
        final List<String> destination;
        if (chooseFolderDestination == null) {
          destination = const <String>[];
        } else {
          // La scelta arriva prima della lettura: l'utente vede subito che
          // l'app ha ricevuto la cartella e non si legge nulla se annulla.
          // Per un symlink verso fuori, il nome mostrato include il
          // percorso risolto (vedi pickerName).
          final chosen = await chooseFolderDestination(pickerName(folderName));
          if (chosen == null) continue;
          destination = chosen.pathSegments;
        }

        try {
          // Tetti cumulativi PRIMA dell'estrazione (ATT-05, R-07): una
          // pre-scansione di soli metadati (conteggio + dimensioni su
          // disco delle note importabili) rifiuta la cartella oltre il
          // budget residuo senza leggerne il contenuto in memoria.
          // L'estrazione resta comunque limitata dai tetti dell'import
          // (512 MiB/5000 file) e il controllo post-estrazione qui sotto
          // copre crescita/sostituzioni avvenute nel frattempo.
          final withinBudget = await _folderWithinBudget(
            Directory(effectivePath),
            maxBytes: maxTotalBytes - totalBytes,
            maxFiles: maxFiles - importedCount(),
          );
          if (!withinBudget) {
            failed.add(path);
            continue;
          }
          final entries = await ImportService.extractFromDirectory(
            Directory(effectivePath),
          );
          if (entries.isEmpty) {
            openedFolders++;
            continue;
          }
          // Byte UTF-8, non unità UTF-16 (R-07): rawContent.length
          // sottocontava il testo non-ASCII fino a ~3×.
          final entriesBytes = entries.fold<int>(
            0,
            (sum, e) => sum + utf8.encode(e.rawContent).length,
          );
          if (importedCount() + entries.length > maxFiles ||
              totalBytes + entriesBytes > maxTotalBytes) {
            failed.add(path);
            continue;
          }

          final result = await ImportService.commitEntries(
            folders,
            notes,
            nestImportEntriesUnderFolder(
              entries,
              rootFolderName: folderName,
              destinationPath: destination,
            ),
          );
          openedFolders++;
          importedNotes += result.importedNotes;
          importedFolders += result.importedFolders;
          totalBytes += entriesBytes;
        } catch (_) {
          failed.add(path);
        }
        continue;
      }

      if (type != FileSystemEntityType.file) {
        failed.add(path);
        continue;
      }

      if (!hasImportableExtension(path)) {
        // PDF e immagini diventano allegati (stessa cartella di destinazione
        // dei file di testo: scelta dall'utente o cartella corrente).
        if (attachments != null && mimeForFileName(path) != null) {
          try {
            final size = await File(effectivePath).length();
            final remaining = maxTotalBytes - totalBytes;
            if (size > remaining) {
              failed.add(path);
              continue;
            }
            final gate = await symlinkGate(
              pickerWillShow: chooseFileDestination != null,
            );
            if (gate == 1) continue;
            if (gate == 2) {
              failed.add(path);
              continue;
            }
            var folderId = defaultFileFolderId;
            if (chooseFileDestination != null) {
              final chosen = await chooseFileDestination(
                pickerName(p.basename(path)),
              );
              if (chosen == null) continue;
              folderId = chosen.folderId;
            }
            // Budget residuo all'ingestor (R-07): la dimensione misurata
            // sopra può crescere durante l'attesa del picker; l'ingest
            // deve fermarsi a `remaining`, non al cap per singolo file.
            final added = await attachments.addFromPath(
              effectivePath,
              folderId: folderId,
              maxBytes: remaining,
            );
            if (added) {
              attachedFiles++;
              // Addebita la dimensione reale a ingest finito (può essere
              // cresciuta entro il budget); se non è più misurabile,
              // addebita l'intero budget residuo, in via conservativa.
              var charged = remaining;
              try {
                charged = await File(effectivePath).length();
              } catch (_) {}
              totalBytes += math.min(charged, remaining);
            } else {
              failed.add(path);
            }
          } catch (_) {
            failed.add(path);
          }
          continue;
        }
        ignored.add(path);
        continue;
      }

      // Ramo nota: tetti di conteggio e byte già applicati sopra in forma
      // cumulativa; qui restano il tetto per singola nota e la lettura
      // limitata anti-TOCTOU (ATT-13).
      try {
        final file = File(effectivePath);
        final size = await file.length();
        final remaining = maxTotalBytes - totalBytes;
        if (size > ImportService.maxEntryBytes || size > remaining) {
          failed.add(path);
          continue;
        }
        final gate = await symlinkGate(
          pickerWillShow: chooseFileDestination != null,
        );
        if (gate == 1) continue;
        if (gate == 2) {
          failed.add(path);
          continue;
        }

        // "Apri con Scripta" chiede dove mettere il file; il drag & drop usa
        // invece la cartella già selezionata nell'app (nessun dialog).
        var folderId = defaultFileFolderId;
        if (chooseFileDestination != null) {
          final chosen = await chooseFileDestination(
            pickerName(p.basename(path)),
          );
          if (chosen == null) continue;
          folderId = chosen.folderId;
        }

        final readLimit = math.min(ImportService.maxEntryBytes, remaining);
        final bytes = await ImportService.readLimitedBytes(
          file.openRead(),
          readLimit,
        );
        if (bytes.length > readLimit) {
          failed.add(path);
          continue;
        }
        totalBytes += bytes.length;

        final rawContent = utf8.decode(bytes, allowMalformed: true);
        final parsed = parseNoteFile(rawContent, p.basename(path));
        await notes.createNoteFromContent(
          title: parsed.title,
          content: parsed.content,
          folderId: folderId,
        );
        openedFiles++;
      } catch (_) {
        failed.add(path);
      }
    }

    return ExternalOpenOutcome(
      openedFiles: openedFiles,
      importedNotes: importedNotes,
      importedFolders: importedFolders,
      openedFolders: openedFolders,
      attachedFiles: attachedFiles,
      ignoredPaths: ignored,
      failedPaths: failed,
    );
  }

  /// Vero se il bersaglio [resolved] sta nella STESSA cartella che
  /// contiene il link [linkPath] (confronto su percorsi canonici): in quel
  /// caso aprire il link non legge nulla che l'utente non abbia già messo
  /// in quella cartella, e non serve conferma.
  ///
  /// Non basta "dentro il parent" (R-02): un link in home verso
  /// `~/Documenti/privati/segreto.md` è dentro il parent ma non è locale,
  /// e un bersaglio in un sottoalbero arbitrario del parent non è nella
  /// stessa cartella di lavoro. Home e root come parent non esentano mai.
  static Future<bool> _isSameDirectoryTarget(
    String linkPath,
    String resolved,
  ) async {
    try {
      final parent = Directory(p.dirname(p.absolute(linkPath)));
      final parentCanonical = await parent.resolveSymbolicLinks();
      if (p.equals(parentCanonical, p.rootPrefix(parentCanonical))) {
        return false;
      }
      final home = await _homeCanonical();
      if (home != null && p.equals(parentCanonical, home)) return false;
      final targetDir = p.dirname(p.normalize(p.absolute(resolved)));
      return p.equals(targetDir, parentCanonical);
    } catch (_) {
      return false;
    }
  }

  /// Vero se un symlink ANTENATO di [path] (un componente della catella
  /// delle cartelle, non l'ultimo) reindirizza fuori dall'albero logico
  /// scelto (R-02): es. `pacchetto/a/nota.md` con `a` link a una cartella
  /// privata. In quel caso il percorso reale va mostrato/confermato come
  /// per un link diretto.
  ///
  /// Eccezioni deliberate, altrimenti posizioni legittime chiederebbero
  /// conferma a ogni apertura:
  /// - redirect INTERNO allo stesso albero (il bersaglio resta dentro la
  ///   cartella che contiene il link-antenato, es. `a` → `pacchetto/real`,
  ///   `/tmp` → `/private/tmp`): il contenuto è già nell'albero scelto;
  /// - componenti a livello di home o sopra (la home stessa può essere un
  ///   symlink, es. verso un altro disco: è la configurazione dell'utente,
  ///   non un archivio estratto);
  /// - `/data/user/<id>` su Android, alias di sistema della cache app.
  static Future<bool> _ancestorEscapes(String path) async {
    try {
      final home = _homeDir();
      var dir = p.dirname(p.normalize(p.absolute(path)));
      while (!p.equals(dir, p.dirname(dir))) {
        final type = await FileSystemEntity.type(dir, followLinks: false);
        if (type == FileSystemEntityType.link &&
            !_isAtOrAboveHome(dir, home) &&
            !_androidUserDir.hasMatch(dir)) {
          final target = await Directory(dir).resolveSymbolicLinks();
          final parentCanonical = await Directory(
            p.dirname(dir),
          ).resolveSymbolicLinks();
          final internal =
              p.equals(target, parentCanonical) ||
              p.isWithin(parentCanonical, target);
          if (!internal) return true;
        }
        dir = p.dirname(dir);
      }
      return false;
    } catch (_) {
      // Fail-closed: se non si riesce a verificare, si chiede conferma.
      return true;
    }
  }

  static final RegExp _androidUserDir = RegExp(r'^/data/user/\d+$');

  static bool _isAtOrAboveHome(String dir, String? home) {
    if (home == null) return false;
    return p.equals(dir, home) || p.isWithin(dir, home);
  }

  static String? _homeDir() {
    final raw =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (raw == null || raw.trim().isEmpty) return null;
    return p.normalize(p.absolute(raw.trim()));
  }

  static String? _homeCanonicalCache;
  static bool _homeCanonicalResolved = false;

  static Future<String?> _homeCanonical() async {
    if (_homeCanonicalResolved) return _homeCanonicalCache;
    _homeCanonicalResolved = true;
    final home = _homeDir();
    if (home == null) return null;
    try {
      _homeCanonicalCache = await Directory(home).resolveSymbolicLinks();
    } catch (_) {
      _homeCanonicalCache = home;
    }
    return _homeCanonicalCache;
  }

  /// Pre-scansione di soli metadati (R-07): vero se le note importabili
  /// sotto [root] stanno entro [maxBytes] (dimensioni su disco) e
  /// [maxFiles]. Si ferma appena il budget è superato, senza leggere
  /// contenuti. Specchia le regole di selezione dell'estrazione (estensioni
  /// importabili, niente symlink seguiti, niente AppleDouble/`__MACOSX`):
  /// contare file che l'estrazione salterebbe rifiuterebbe cartelle valide.
  static Future<bool> _folderWithinBudget(
    Directory root, {
    required int maxBytes,
    required int maxFiles,
  }) async {
    if (maxBytes < 0 || maxFiles < 0) return false;
    var files = 0;
    var bytes = 0;
    var visited = 0;
    await for (final entity in root.list(
      recursive: true,
      followLinks: false,
    )) {
      // Stesso tetto alle voci visitate dell'estrazione: un albero enorme
      // viene rifiutato qui invece di essere percorso due volte.
      if (++visited > ImportService.maxZipEntries) return false;
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('._') || !hasImportableExtension(name)) continue;
      final relative = p.relative(entity.path, from: root.path);
      final segments = p.split(relative);
      if (segments.length > 1 &&
          segments.first.toLowerCase() == '__macosx') {
        continue;
      }
      files++;
      if (files > maxFiles) return false;
      bytes += await entity.length();
      if (bytes > maxBytes) return false;
    }
    return true;
  }

  /// Nome con cui ricreare la cartella importata. Per una radice di filesystem
  /// (caso limite) non esiste un basename utile: si usa un nome neutro invece
  /// di creare una cartella chiamata "/".
  static String _importedFolderName(String path) {
    final name = p.basename(p.normalize(path)).trim();
    if (name.isEmpty || name == p.separator || name == '/' || name == r'\') {
      return 'Cartella importata';
    }
    return name;
  }
}
