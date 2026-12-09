import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, compute, defaultTargetPlatform, visibleForTesting;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:saf/saf.dart';

import '../../folders/models/folder_node.dart';
import '../../folders/presentation/folder_import_picker.dart';
import '../../folders/providers/folder_provider.dart';
import '../../notes/providers/notes_provider.dart';
import '../../settings/providers/settings_provider.dart';
import '../../sync/models/sync_models.dart';
import '../../sync/providers/sync_provider.dart';
import '../../../core/services/backup_manifest.dart';
import 'import_parser.dart';

/// Importazione di note/cartelle da un backup ZIP (creato da
/// [ExportService.exportAllAsZip]/[ExportService.exportFolderAsZip]) o da una
/// cartella scelta direttamente sul filesystem.
///
/// PRINCIPI:
///  - SOLO ADDITIVO: non viene mai modificata o cancellata una nota o una
///    cartella esistente. Le cartelle il cui nome coincide (case-insensitive)
///    con una già presente nello stesso "livello" vengono riutilizzate (le
///    note vengono quindi aggiunte al loro interno); le note vengono SEMPRE
///    create come nuove entità con un id fresco, mai fatte combaciare con
///    una esistente, per evitare qualunque rischio di sovrascrittura
///    distruttiva di contenuto già presente.
///  - STRUTTURA E TITOLI COME NELL'ESPORTAZIONE: le note che l'esportazione
///    raccoglie in `Non_Catalogate/` tornano alla radice ("Tutte le note")
///    invece di ricreare quella cartella, e il titolo di una nota è il nome
///    del suo file (un `# Titolo` in testa lo sostituisce solo se ne è
///    l'eco). Le regole stanno in `import_parser.dart`, accanto alle
///    convenzioni dell'esportazione che condividono.
///  - NESSUN BLOCCO DELL'INTERFACCIA: la lettura di file/ZIP di grandi
///    dimensioni avviene con API asincrone (`Directory.list`, lettura bytes
///    async) invece delle controparti sincrone, e l'inserimento delle note
///    nello stato dell'app avviene in un'unica operazione di blocco (vedi
///    `NotesNotifier.importNotesBulk`) invece che nota per nota.
class ImportService {
  ImportService._();

  // ---- Limiti anti "zip bomb" / import fuori scala -------------------------
  // Uno ZIP (o una cartella) scelto dall'utente può essere malevolo o
  // semplicemente enorme: senza limiti un archivio piccolo che si espande a
  // gigabyte, o con milioni di voci, esaurirebbe memoria/CPU e bloccherebbe
  // l'app. Tutti i limiti sono verificati PRIMA di decomprimere/leggere il
  // contenuto (dimensioni dichiarate) e, dove possibile, anche dopo.
  static const int maxZipBytes = 100 * 1024 * 1024; // ZIP compresso: 100 MiB
  static const int maxZipEntries = 20000; // voci totali nell'archivio
  static const int maxImportedFiles =
      5000; // file .md/.markdown/.txt importabili
  static const int maxEntryBytes = 10 * 1024 * 1024; // singola nota: 10 MiB
  static const int maxTotalUncompressedBytes =
      200 * 1024 * 1024; // somma: 200 MiB
  static const int maxFolderDepth = 32;
  static const int maxImportedFolders = 5000;

  /// Blocco di lettura SAF. La dimensione dichiarata da un provider può
  /// mentire: leggere a blocchi piccoli evita di allocare in un colpo solo
  /// l'intero buffer dichiarato.
  static const int safReadChunkBytes = 64 * 1024;

  /// Il manifest contiene una copia del testo di TUTTE le note (serve a
  /// ripristinare titolo/contenuto esatti quando il Markdown è ambiguo), quindi
  /// il FILE manifest non può essere soggetto al limite di 10 MiB di una
  /// singola nota: un backup grande ma legittimo diventerebbe non
  /// ripristinabile. Il contenuto della singola nota nel manifest resta però
  /// soggetto a [maxEntryBytes]: il manifest non è una via per aggirarlo.
  static const int maxManifestBytes = maxTotalUncompressedBytes;

  static String _mb(int bytes) => '${bytes ~/ (1024 * 1024)} MiB';

  /// Mostra un piccolo selettore con le due modalità di importazione
  /// supportate (file ZIP o cartella), richiamato dalla voce "Importa" nel
  /// menu principale (tre punti) della sidebar delle cartelle.
  static Future<void> showImportOptions(BuildContext context, WidgetRef ref) {
    return showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Row(
                  children: [
                    Text(
                      'Importa note',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
              ),
              ListTile(
                leading: const Icon(Icons.folder_zip_outlined),
                title: const Text('Da file ZIP'),
                subtitle: const Text('Un backup esportato in precedenza'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  importFromZipFile(context, ref);
                },
              ),
              ListTile(
                leading: const Icon(Icons.drive_folder_upload_outlined),
                title: const Text('Da cartella'),
                subtitle: const Text(
                  'Una cartella di file .md sul dispositivo',
                ),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  importFromFolder(context, ref);
                },
              ),
            ],
          ),
        );
      },
    );
  }

  /// Importa selezionando un singolo file .zip.
  static Future<void> importFromZipFile(
    BuildContext context,
    WidgetRef ref,
  ) async {
    try {
      final Uint8List bytes;
      try {
        if (defaultTargetPlatform == TargetPlatform.android) {
          // SAF legge il content URI in streaming: il file non viene prima
          // copiato nella cache dell'app senza limite dal picker nativo.
          final saf = Saf();
          final picked = await saf.pickFile();
          if (picked == null || picked.isDir || !context.mounted) return;
          if (p.extension(picked.name).toLowerCase() != '.zip') {
            _showSnack(
              context,
              'Seleziona un file ZIP da importare.',
              isError: true,
            );
            return;
          }
          bytes = await readLimitedBytes(
            await saf.readFileStream(picked.uri, bufferSize: safReadChunkBytes),
            maxZipBytes,
          );
        } else {
          // file_picker 13.x espone pickFile() per selezioni singole; pickFiles()
          // consente più selezioni e non è adatto a questo flusso. Il metodo
          // restituisce null quando l'utente annulla.
          final picked = await FilePicker.pickFile(
            dialogTitle: 'Seleziona un backup ZIP da importare',
            type: FileType.custom,
            allowedExtensions: ['zip'],
          );
          if (picked == null || !context.mounted) return;
          // Non usare readAsBytes(): con sorgenti pathless materializzerebbe
          // l'intero ZIP prima del controllo di dimensione. Lo stream del
          // picker viene consumato al massimo fino a maxZipBytes + 1; il byte
          // aggiuntivo basta a rifiutare l'archivio e interrompe la lettura
          // anche quando il provider non espone un path o una size affidabile.
          bytes = await readLimitedBytes(
            picked.readAsByteStream(),
            maxZipBytes,
          );
        }
      } catch (_) {
        if (context.mounted) {
          _showSnack(
            context,
            'Impossibile leggere il file selezionato.',
            isError: true,
          );
        }
        return;
      }

      if (bytes.length > maxZipBytes) {
        if (context.mounted) {
          _showSnack(
            context,
            'File ZIP troppo grande (massimo ${_mb(maxZipBytes)}).',
            isError: true,
          );
        }
        return;
      }

      if (!context.mounted) return;
      await _runImport(context, ref, () async => _extractFromZipBytes(bytes));
    } catch (e) {
      if (context.mounted) {
        _showSnack(
          context,
          'Errore durante la lettura dello ZIP: $e',
          isError: true,
        );
      }
    }
  }

  /// Importa selezionando direttamente una cartella dal filesystem.
  static Future<void> importFromFolder(
    BuildContext context,
    WidgetRef ref,
  ) async {
    try {
      // ANDROID: il percorso restituito da file_picker non è leggibile con
      // dart:io sotto lo scoped storage di Android 11+ (targetSdk 37): per
      // una cartella di documenti non multimediali `Directory.list()` vede
      // una vista vuota. Si attraversa quindi l'albero tramite SAF, che
      // legge i file con il ContentResolver sull'URI concesso dall'utente.
      if (defaultTargetPlatform == TargetPlatform.android) {
        final saf = Saf();
        final dir = await saf.pickDirectory(
          writePermission: false,
          // Il permesso serve solo per questa importazione immediata: non
          // lasciamo grant persistenti sulla cartella dell'utente.
          persistablePermission: false,
        );
        if (dir == null || !dir.isDir) return;

        if (!context.mounted) return;
        final destination = await showFolderImportDestinationPicker(
          context,
          ref,
          folderName: dir.name,
        );
        if (destination == null || !context.mounted) return;

        await _runImport(
          context,
          ref,
          () async => ImportBundle(
            entries: nestImportEntriesUnderFolder(
              await extractFromSafDirectory(saf, dir),
              rootFolderName: dir.name,
              destinationPath: destination,
            ),
          ),
        );
        return;
      }

      // Fuori da Android, file_picker 13.4+ restituisce una file URI.
      // Android resta volutamente sul flusso SAF sopra: una content:// URI
      // non deve mai essere convertita in un normale path dart:io.
      final directoryUri = await FilePicker.pickDirectory(
        dialogTitle: 'Seleziona la cartella da importare',
      );
      if (directoryUri == null) return;
      if (directoryUri.scheme != 'file') {
        throw StateError(
          'Il selettore ha restituito una URI non-file su una piattaforma non Android.',
        );
      }
      final dirPath = directoryUri.toFilePath();

      final folderName = p.basename(p.normalize(dirPath));
      if (!context.mounted) return;
      final destination = await showFolderImportDestinationPicker(
        context,
        ref,
        folderName: folderName,
      );
      if (destination == null || !context.mounted) return;

      await _runImport(
        context,
        ref,
        () async => ImportBundle(
          entries: nestImportEntriesUnderFolder(
            await extractFromDirectory(Directory(dirPath)),
            rootFolderName: folderName,
            destinationPath: destination,
          ),
        ),
      );
    } catch (e) {
      if (context.mounted) {
        _showSnack(
          context,
          'Errore durante la lettura della cartella: $e',
          isError: true,
        );
      }
    }
  }

  /// Pipeline comune: mostra un indicatore di avanzamento non-bloccante per
  /// l'utente (ma senza mai freezare l'app, dato che tutto il lavoro pesante
  /// è asincrono), estrae le voci grezze, le materializza in cartelle/note
  /// reali e mostra un riepilogo finale.
  static Future<void> _runImport(
    BuildContext context,
    WidgetRef ref,
    Future<ImportBundle> Function() extract,
  ) async {
    _showLoadingDialog(context);
    try {
      final bundle = await extract();
      final result = await _commitEntries(ref, bundle);
      if (context.mounted) Navigator.of(context, rootNavigator: true).pop();

      if (bundle.entries.isEmpty && bundle.emptyFolderPaths.isEmpty) {
        if (context.mounted) {
          _showSnack(context, 'Nessuna nota Markdown trovata da importare.');
        }
        return;
      }

      if (context.mounted) {
        _showSnack(
          context,
          'Importazione completata: ${result.importedNotes} note'
          '${result.importedFolders > 0 ? ' e ${result.importedFolders} nuove cartelle' : ''}.',
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        _showSnack(
          context,
          'Errore durante l\'importazione: $e',
          isError: true,
        );
      }
    }
  }

  static void _showLoadingDialog(BuildContext context) {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            SizedBox(width: 16),
            Expanded(child: Text('Importazione in corso...')),
          ],
        ),
      ),
    );
  }

  static void _showSnack(
    BuildContext context,
    String message, {
    bool isError = false,
  }) {
    if (!context.mounted) return;
    final theme = Theme.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: isError
            ? Row(
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    size: 18,
                    color: theme.colorScheme.error,
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(message)),
                ],
              )
            : Text(message),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  // ---------------------------------------------------------------------
  // Estrazione: ZIP
  // ---------------------------------------------------------------------

  /// Decodifica ed estrae le voci di uno ZIP potenzialmente grande.
  ///
  /// `ZipDecoder().decodeBytes` è CPU-bound e sincrono: eseguito
  /// direttamente sull'isolate principale bloccherebbe il thread della UI
  /// (frame freeze/jank) per l'intera durata della decompressione su backup
  /// voluminosi. Con [compute] il lavoro pesante viene invece eseguito su un
  /// isolate dedicato, lasciando la UI reattiva; [decodeZipEntries] è
  /// un metodo statico (non una closure) proprio perché è questo il
  /// requisito di `compute` per poter essere invocato nel nuovo isolate.
  static Future<ImportBundle> _extractFromZipBytes(Uint8List bytes) {
    return compute(decodeZipBundle, bytes);
  }

  /// Parte sincrona di [_extractFromZipBytes]. Pubblica solo perché i test
  /// la invocano direttamente, senza isolate.
  @visibleForTesting
  static List<ImportEntry> decodeZipEntries(Uint8List bytes) =>
      decodeZipBundle(bytes).entries;

  /// Validazione del central directory ZIP eseguita PRIMA di `ZipDecoder`.
  /// Non decomprime nulla: limita numero di voci, dimensione complessiva,
  /// singola voce, ZIP64, cifratura e symlink.
  static void _preflightZip(Uint8List bytes) {
    if (bytes.length < 22) {
      throw const FormatException('ZIP non valido o troncato.');
    }

    // archive 4.5.2 seleziona la firma EOCD più vicina alla fine del file,
    // indipendentemente dalla lunghezza del commento, e legge il commento
    // troncandolo a EOF. La preflight deve usare la stessa selezione: saltare
    // un EOCD con commento troppo lungo permetterebbe a un EOCD-esca di
    // nascondere quello valido e di far validare una directory diversa da
    // quella che il decoder poi legge.
    var eocd = -1;
    final minOffset = bytes.length - 22 - 0xffff;
    for (var i = bytes.length - 22; i >= (minOffset < 0 ? 0 : minOffset); i--) {
      if (_u32(bytes, i) != 0x06054b50) continue;
      eocd = i;
      break;
    }
    if (eocd < 0) {
      throw const FormatException('ZIP non valido: central directory assente.');
    }
    final eocdCommentLength = _u16(bytes, eocd + 20);
    if (eocd + 22 + eocdCommentLength != bytes.length) {
      throw const FormatException('ZIP non valido: EOCD non allineato.');
    }
    // archive segue incondizionatamente il locator ZIP64 a eocd-20, anche
    // quando i campi EOCD non hanno i valori sentinella. Il locator può
    // sovrascrivere offset e dimensione della directory: va rifiutato prima
    // del decode, non solo quando l'EOCD dichiara ZIP64.
    if (eocd >= 20 && _u32(bytes, eocd - 20) == 0x07064b50) {
      throw const FormatException('ZIP64 non supportato per l\'importazione.');
    }

    final disk = _u16(bytes, eocd + 4);
    final cdDisk = _u16(bytes, eocd + 6);
    final entriesOnDisk = _u16(bytes, eocd + 8);
    final entries = _u16(bytes, eocd + 10);
    final cdSize = _u32(bytes, eocd + 12);
    final cdOffset = _u32(bytes, eocd + 16);

    if (disk != 0 || cdDisk != 0 || entriesOnDisk != entries) {
      throw const FormatException('ZIP multi-volume non supportato.');
    }
    if (entries == 0xffff || cdOffset == 0xffffffff || cdSize == 0xffffffff) {
      throw const FormatException('ZIP64 non supportato per l\'importazione.');
    }
    if (entries > maxZipEntries) {
      throw const FormatException(
        'ZIP con troppe voci (massimo $maxZipEntries).',
      );
    }
    final cdEnd = cdOffset + cdSize;
    if (cdEnd > bytes.length) {
      throw const FormatException(
        'ZIP non valido: central directory corrotta.',
      );
    }

    // archive 4.5.2 ignora il conteggio EOCD e scorre TUTTI i record dentro
    // cdSize. La preflight deve fare lo stesso: fermarsi a `entries` lascerebbe
    // record "nascosti" (anche symlink decompressi eagerly dal decoder) fuori
    // da ogni limite. In più si rifiuta un EOCD incoerente, così preflight e
    // decoder non possono vedere due directory diverse.
    var position = cdOffset;
    var actualEntries = 0;
    var totalBytes = 0;
    while (position < cdEnd) {
      if (position + 46 > cdEnd || _u32(bytes, position) != 0x02014b50) {
        throw const FormatException(
          'ZIP non valido: voce del central directory corrotta.',
        );
      }

      final madeBy = _u16(bytes, position + 4);
      final flags = _u16(bytes, position + 8);
      final method = _u16(bytes, position + 10);
      final compressedSize = _u32(bytes, position + 20);
      final uncompressedSize = _u32(bytes, position + 24);
      final nameLength = _u16(bytes, position + 28);
      final extraLength = _u16(bytes, position + 30);
      final commentLength = _u16(bytes, position + 32);
      final externalAttributes = _u32(bytes, position + 38);
      final nameStart = position + 46;
      final nextPosition = nameStart + nameLength + extraLength + commentLength;
      if (nextPosition > cdEnd) {
        throw const FormatException(
          'ZIP non valido: nome della voce fuori dai limiti.',
        );
      }
      if (compressedSize == 0xffffffff || uncompressedSize == 0xffffffff) {
        throw const FormatException(
          'ZIP64 non supportato per l\'importazione.',
        );
      }
      if (flags & 0x0001 != 0) {
        throw const FormatException('ZIP cifrato non supportato.');
      }
      if (method != 0 && method != 8) {
        throw const FormatException('Metodo di compressione non supportato.');
      }

      // Creatore Unix + permessi 0xA000: symlink. Non va mai importato.
      if (madeBy >> 8 == 3 && ((externalAttributes >> 16) & 0xf000) == 0xa000) {
        throw const FormatException(
          'Il backup contiene un collegamento simbolico non supportato.',
        );
      }

      final rawName = utf8.decode(
        bytes.sublist(nameStart, nameStart + nameLength),
        allowMalformed: true,
      );
      final limit = _normalizeManifestPath(rawName) == backupManifestFileName
          ? maxManifestBytes
          : maxEntryBytes;
      if (uncompressedSize > limit) {
        throw FormatException('La voce "$rawName" supera ${_mb(limit)}.');
      }
      totalBytes += uncompressedSize;
      if (totalBytes > maxTotalUncompressedBytes) {
        throw FormatException(
          'Contenuto complessivo troppo grande (massimo ${_mb(maxTotalUncompressedBytes)} decompressi).',
        );
      }
      actualEntries++;
      if (actualEntries > maxZipEntries) {
        throw const FormatException(
          'ZIP con troppe voci (massimo $maxZipEntries).',
        );
      }
      position = nextPosition;
    }
    if (position != cdEnd) {
      throw const FormatException(
        'ZIP non valido: central directory non allineata.',
      );
    }
    if (actualEntries != entries) {
      throw const FormatException('ZIP non valido: numero di voci incoerente.');
    }
  }

  static int _u16(Uint8List bytes, int offset) =>
      bytes[offset] | (bytes[offset + 1] << 8);

  static int _u32(Uint8List bytes, int offset) =>
      bytes[offset] |
      (bytes[offset + 1] << 8) |
      (bytes[offset + 2] << 16) |
      (bytes[offset + 3] << 24);

  @visibleForTesting
  static ImportBundle decodeZipBundle(Uint8List bytes) {
    if (bytes.length > maxZipBytes) {
      throw FormatException('ZIP troppo grande (massimo ${_mb(maxZipBytes)}).');
    }

    // Il decoder dell'archivio legge TUTTO il central directory e, per le
    // voci symlink, ne decomprime subito il contenuto. La preflight legge
    // prima numero di voci, dimensioni dichiarate e tipo di file direttamente
    // dal central directory: un archivio ostile viene rifiutato senza
    // costruire l'Archive né decomprimere nulla.
    _preflightZip(bytes);

    final archive = ZipDecoder().decodeBytes(bytes);
    if (archive.files.length > maxZipEntries) {
      throw const FormatException(
        'ZIP con troppe voci (massimo $maxZipEntries).',
      );
    }
    final entries = <ImportEntry>[];
    var totalBytes = 0;

    // Il manifest è alla radice. Un manifest presente ma illeggibile NON
    // deve essere ignorato silenziosamente: perderemmo proprio i metadati che
    // il backup promette di conservare. Meglio un errore chiaro.
    BackupManifest? manifest;
    for (final file in archive.files) {
      if (!file.isFile) continue;
      if (_normalizeManifestPath(file.name) != backupManifestFileName) {
        continue;
      }
      if (file.size > maxManifestBytes) {
        throw const FormatException('Manifest del backup troppo grande.');
      }
      final contentBytes = file.content as List<int>;
      if (contentBytes.length > maxManifestBytes) {
        throw const FormatException('Manifest del backup troppo grande.');
      }
      totalBytes += contentBytes.length;
      if (totalBytes > maxTotalUncompressedBytes) {
        throw FormatException(
          'Contenuto complessivo troppo grande (massimo ${_mb(maxTotalUncompressedBytes)} decompressi).',
        );
      }
      final raw = utf8.decode(contentBytes, allowMalformed: true);
      try {
        manifest = BackupManifest.decode(raw);
      } catch (e) {
        throw FormatException('Manifest del backup non valido: $e');
      }
      // Seconda guardia (la prima è dentro BackupManifest.fromJson, prima
      // della costruzione degli oggetti).
      if (manifest.folders.length > BackupManifest.maxItems ||
          manifest.notes.length > BackupManifest.maxItems) {
        throw const FormatException('Manifest del backup con troppi elementi.');
      }
      // Il file manifest può superare i 10 MiB (contiene tutte le note), ma il
      // contenuto della singola nota no: altrimenti il manifest sarebbe una
      // via per aggirare il limite applicato ai file Markdown.
      for (final note in manifest.notes) {
        if (note.content.length > maxEntryBytes ||
            utf8.encode(note.content).length > maxEntryBytes) {
          throw FormatException(
            'Il manifest contiene una nota oltre ${_mb(maxEntryBytes)}.',
          );
        }
      }
      break;
    }

    final notesByPath = <String, BackupNote>{
      if (manifest != null)
        for (final note in manifest.notes)
          _normalizeManifestPath(note.path): note,
    };

    for (final file in archive.files) {
      if (!file.isFile) continue;
      // Difesa in profondità e rumore dei sistemi operativi: uno ZIP
      // malformato/malevole non deve poter referenziare percorsi fuori dalla
      // gerarchia che stiamo costruendo (path traversal, percorsi assoluti,
      // lettere di unità Windows) e gli ZIP di macOS portano con sé cartelle
      // di metadati. `null` = voce da ignorare. Qui si decide anche che le
      // note di `Non_Catalogate/` tornano alla radice (vedi import_parser).
      if (file.isSymbolicLink) {
        throw const FormatException(
          'Il backup contiene un collegamento simbolico non supportato.',
        );
      }
      final location = mapZipEntryPath(file.name);
      if (location == null) continue;
      if (location.folders.length > maxFolderDepth) {
        throw const FormatException(
          'Percorso troppo profondo (massimo $maxFolderDepth livelli).',
        );
      }
      final fileName = location.fileName;

      // Limiti verificati sulla dimensione DICHIARATA, prima di accedere a
      // `file.content` (che è ciò che decomprime davvero il contenuto).
      if (entries.length >= maxImportedFiles) {
        throw const FormatException(
          'Troppi file da importare (massimo $maxImportedFiles).',
        );
      }
      if (file.size > maxEntryBytes) {
        throw FormatException(
          'Il file "$fileName" supera ${_mb(maxEntryBytes)}.',
        );
      }
      final contentBytes = file.content as List<int>;
      // La dimensione dichiarata nell'header può mentire: si ricontrolla
      // quella effettiva.
      if (contentBytes.length > maxEntryBytes) {
        throw FormatException(
          'Il file "$fileName" supera ${_mb(maxEntryBytes)}.',
        );
      }
      totalBytes += contentBytes.length;
      if (totalBytes > maxTotalUncompressedBytes) {
        throw FormatException(
          'Contenuto complessivo troppo grande (massimo ${_mb(maxTotalUncompressedBytes)} decompressi).',
        );
      }
      final rawContent = utf8.decode(contentBytes, allowMalformed: true);

      entries.add(
        ImportEntry(
          folderPathSegments: location.folders,
          fileName: fileName,
          rawContent: rawContent,
          manifestNote: notesByPath[_normalizeManifestPath(file.name)],
        ),
      );
    }

    return ImportBundle(
      entries: entries,
      emptyFolderPaths: [
        if (manifest != null)
          for (final folder in manifest.folders) folder.path,
      ],
      settings: manifest?.settings,
    );
  }

  static String _normalizeManifestPath(String path) =>
      path.replaceAll('\\', '/').replaceFirst(RegExp(r'^\./'), '');

  // ---------------------------------------------------------------------
  // Estrazione: cartella su filesystem
  // ---------------------------------------------------------------------

  /// Legge al massimo [limit] + 1 byte da [stream], poi annulla la lettura.
  /// Basta a distinguere un contenuto oltre il limite da uno valido senza
  /// fidarsi della dimensione dichiarata (che può cambiare fra il controllo e
  /// la lettura, o mentire del tutto).
  @visibleForTesting
  static Future<Uint8List> readLimitedBytes(
    Stream<List<int>> stream,
    int limit,
  ) async {
    final builder = BytesBuilder(copy: false);
    var readBytes = 0;
    await for (final chunk in stream) {
      if (chunk.isEmpty) continue;
      final missing = limit + 1 - readBytes;
      if (chunk.length >= missing) {
        builder.add(chunk.sublist(0, missing));
        break;
      }
      builder.add(chunk);
      readBytes += chunk.length;
    }
    return builder.takeBytes();
  }

  /// Legge ricorsivamente una cartella scelta dall'utente o aperta
  /// dall'esterno ("Apri con Scripta", drag & drop di una cartella).
  static Future<List<ImportEntry>> extractFromDirectory(Directory root) =>
      _extractFromDirectory(root, maxVisitedEntries: maxZipEntries);

  @visibleForTesting
  static Future<List<ImportEntry>> extractFromDirectoryWithLimit(
    Directory root, {
    required int maxVisitedEntries,
  }) => _extractFromDirectory(root, maxVisitedEntries: maxVisitedEntries);

  static Future<List<ImportEntry>> _extractFromDirectory(
    Directory root, {
    required int maxVisitedEntries,
  }) async {
    final entries = <ImportEntry>[];
    var totalBytes = 0;
    var visitedEntries = 0;

    // Directory.list (async) invece di listSync: evita di bloccare
    // l'isolate principale mentre si attraversano cartelle potenzialmente
    // molto grandi.
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      // Count all visited entities before filtering: ignored files and
      // directories must not allow an arbitrarily large tree to be walked.
      if (++visitedEntries > maxVisitedEntries) {
        throw FormatException(
          'Troppe voci nella cartella (massimo $maxVisitedEntries).',
        );
      }
      if (entity is! File) continue;

      // Percorso relativo alla cartella scelta, calcolato e spezzato con le
      // regole NATIVE della piattaforma (`\` e lettere di unità su Windows,
      // `/` altrove). Prima si confrontava il prefisso testuale dopo aver
      // trasformato ogni `\` in `/`, anche su piattaforme dove `\` è un
      // carattere legale di un nome di file.
      final location = mapFilePath(entity.path, rootPath: root.path);
      if (location == null) continue;
      if (location.folders.length > maxFolderDepth) {
        throw const FormatException(
          'Percorso troppo profondo (massimo $maxFolderDepth livelli).',
        );
      }
      final fileName = location.fileName;

      // Stessi limiti dello ZIP, controllati sulla dimensione su disco PRIMA
      // di leggere il file.
      if (entries.length >= maxImportedFiles) {
        throw const FormatException(
          'Troppi file da importare (massimo $maxImportedFiles).',
        );
      }
      final remainingTotalBytes = maxTotalUncompressedBytes - totalBytes;
      final readLimit = maxEntryBytes < remainingTotalBytes
          ? maxEntryBytes
          : remainingTotalBytes;
      // Lettura limitata: `length()` può cambiare fra il controllo e la
      // lettura (TOCTOU), quindi il limite si applica ai byte realmente letti.
      final bytes = await readLimitedBytes(entity.openRead(), readLimit);
      if (bytes.length > maxEntryBytes) {
        throw FormatException(
          'Il file "$fileName" supera ${_mb(maxEntryBytes)}.',
        );
      }
      totalBytes += bytes.length;
      if (totalBytes > maxTotalUncompressedBytes) {
        throw FormatException(
          'Contenuto complessivo troppo grande (massimo ${_mb(maxTotalUncompressedBytes)}).',
        );
      }

      entries.add(
        ImportEntry(
          folderPathSegments: location.folders,
          fileName: fileName,
          rawContent: utf8.decode(bytes, allowMalformed: true),
        ),
      );
    }

    return entries;
  }

  /// Legge ricorsivamente una cartella scelta tramite SAF (Android).
  ///
  /// `Saf.walk` emette le voci in ordine depth-first con percorsi POSIX
  /// relativi alla radice; i file vengono letti dal ContentResolver, mai da
  /// un percorso `dart:io`. Valgono gli stessi limiti dell'import da
  /// filesystem/ZIP: numero di note, dimensione della singola nota, totale
  /// decompresso e profondità. Le cartelle vuote non vengono ricreate, come
  /// per l'import da filesystem.
  ///
  /// Pubblica solo perché i test la invocano con un `SafPlatform` finto.
  @visibleForTesting
  static Future<List<ImportEntry>> extractFromSafDirectory(
    Saf saf,
    SafDocumentFile root,
  ) async {
    final entries = <ImportEntry>[];
    var totalBytes = 0;
    var visitedEntries = 0;

    await for (final entry in saf.walk(root.uri)) {
      // Anche le voci non importabili contano: un provider può enumerare un
      // albero enorme (o ciclico) e tenere l'app bloccata nella finestra di
      // avanzamento. Il limite è lo stesso già usato per le voci ZIP.
      if (++visitedEntries > maxZipEntries) {
        throw const FormatException(
          'Troppe voci nella cartella (massimo $maxZipEntries).',
        );
      }
      final file = entry.file;
      if (file.isDir) continue;

      final location = mapSafEntryPath(entry.relativePath);
      if (location == null) continue;
      if (location.folders.length > maxFolderDepth) {
        throw const FormatException(
          'Percorso troppo profondo (massimo $maxFolderDepth livelli).',
        );
      }
      final fileName = location.fileName;

      if (entries.length >= maxImportedFiles) {
        throw const FormatException(
          'Troppi file da importare (massimo $maxImportedFiles).',
        );
      }
      // La dimensione dichiarata dal provider viene controllata prima di
      // leggere; quella effettiva dopo, perché può mentire. La lettura è
      // però a blocchi e si ferma al limite reale: un provider che dichiara
      // una dimensione falsa (o che non termina mai) non può far allocare
      // memoria illimitata prima del controllo successivo.
      if (file.length > maxEntryBytes) {
        throw FormatException(
          'Il file "$fileName" supera ${_mb(maxEntryBytes)}.',
        );
      }
      if (totalBytes + file.length > maxTotalUncompressedBytes) {
        throw FormatException(
          'Contenuto complessivo troppo grande (massimo ${_mb(maxTotalUncompressedBytes)}).',
        );
      }
      final remainingTotalBytes = maxTotalUncompressedBytes - totalBytes;
      final readLimit = maxEntryBytes < remainingTotalBytes
          ? maxEntryBytes
          : remainingTotalBytes;
      // Si accumula al massimo un byte oltre [readLimit], poi si chiude lo
      // stream: basta a distinguere un file oltre il limite da uno valido.
      final bytes = await readLimitedBytes(
        await saf.readFileStream(file.uri, bufferSize: safReadChunkBytes),
        readLimit,
      );
      if (bytes.length > maxEntryBytes) {
        throw FormatException(
          'Il file "$fileName" supera ${_mb(maxEntryBytes)}.',
        );
      }
      totalBytes += bytes.length;
      if (totalBytes > maxTotalUncompressedBytes) {
        throw FormatException(
          'Contenuto complessivo troppo grande (massimo ${_mb(maxTotalUncompressedBytes)}).',
        );
      }

      entries.add(
        ImportEntry(
          folderPathSegments: location.folders,
          fileName: fileName,
          rawContent: utf8.decode(bytes, allowMalformed: true),
        ),
      );
    }

    return entries;
  }

  // ---------------------------------------------------------------------
  // Commit: risolve/crea cartelle e inserisce le note in blocco
  // ---------------------------------------------------------------------

  static Future<({int importedNotes, int importedFolders})> _commitEntries(
    WidgetRef ref,
    ImportBundle bundle,
  ) async {
    final result = await commitEntries(
      ref.read(folderProvider.notifier),
      ref.read(notesProvider.notifier),
      bundle.entries,
      emptyFolderPaths: bundle.emptyFolderPaths,
    );

    // L'import scrive direttamente su SQLite senza passare dai call site UI
    // che di solito notificano la sync: senza questo, note e cartelle
    // importate resterebbero locali fino al prossimo trigger casuale.
    if (result.importedNotes > 0 || result.importedFolders > 0) {
      ref.read(syncProvider.notifier).onFolderStructureChanged();
    }

    // Le impostazioni sono parte del backup completo. `applyRemoteSettings`
    // scrive le preferenze e NON le rimanda al server: un import locale non
    // deve sovrascrivere le impostazioni dell'account senza che l'utente
    // abbia scelto di sincronizzarle.
    final rawSettings = bundle.settings;
    if (rawSettings != null) {
      try {
        final dto = UserSettingsDto.fromJson(
          Map<String, dynamic>.from(rawSettings),
        );
        await ref.read(settingsProvider.notifier).applyRemoteSettings(dto);
      } catch (_) {
        // Un manifest di una versione futura può avere impostazioni con
        // campi sconosciuti: le note sono già importate, non buttiamo via
        // tutto per una preferenza.
      }
    }
    return result;
  }

  /// Materializza [entries] in cartelle e note. Riceve i due notifier invece
  /// di un `WidgetRef` così anche i test lo usano con DAO finti, senza UI.
  static Future<({int importedNotes, int importedFolders})> commitEntries(
    FolderNotifier folders,
    NotesNotifier notes,
    List<ImportEntry> entries, {
    List<String> emptyFolderPaths = const [],
  }) async {
    if (entries.isEmpty && emptyFolderPaths.isEmpty) {
      return (importedNotes: 0, importedFolders: 0);
    }

    final folderIdByPath = <String, String?>{};
    var importedFolders = 0;

    // Le cartelle vuote del manifest non compaiono in nessun percorso di
    // nota: vanno create esplicitamente, altrimenti un backup di una
    // struttura di sole cartelle si "svuota" all'importazione. Le note poi
    // riusano le stesse cartelle grazie alla cache dei path.
    for (final path in emptyFolderPaths) {
      final segments = path
          .split('/')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
      _ensureFolderPath(
        folders,
        segments,
        folderIdByPath,
        onFolderCreated: () => importedFolders++,
      );
    }

    final notesToImport = <ImportedNote>[];

    for (final entry in entries) {
      // Percorso vuoto = radice: nessuna cartella, la nota compare in
      // "Tutte le note".
      final folderId = _ensureFolderPath(
        folders,
        entry.folderPathSegments,
        folderIdByPath,
        onFolderCreated: () => importedFolders++,
      );

      final manifest = entry.manifestNote;
      if (manifest != null) {
        notesToImport.add(
          ImportedNote(
            title: manifest.title,
            content: manifest.content,
            folderId: folderId,
            createdAt: manifest.createdAt,
            updatedAt: manifest.updatedAt,
            isFavorite: manifest.isFavorite,
            isPinned: manifest.isPinned,
            orderIndex: manifest.orderIndex,
          ),
        );
        continue;
      }

      final parsed = parseNoteFile(entry.rawContent, entry.fileName);
      notesToImport.add(
        ImportedNote(
          title: parsed.title,
          content: parsed.content,
          folderId: folderId,
        ),
      );
    }

    final importedNotes = await notes.importNotesBulkDetailed(notesToImport);

    return (importedNotes: importedNotes, importedFolders: importedFolders);
  }

  /// Risolve la catena di segmenti di percorso in un folderId, riusando le
  /// cartelle già esistenti con lo stesso nome allo stesso livello (ricerca
  /// case-insensitive) e creando solo i segmenti mancanti tramite
  /// [FolderNotifier.addFolder] (già sincrono nello stato in-memory, quindi
  /// visibile immediatamente alla prossima iterazione). Una catena vuota è la
  /// radice e restituisce `null`.
  static String? _ensureFolderPath(
    FolderNotifier folders,
    List<String> segments,
    Map<String, String?> cache, {
    required VoidCallback onFolderCreated,
  }) {
    if (segments.isEmpty) return null;
    if (segments.length > maxFolderDepth) {
      throw const FormatException(
        'Percorso troppo profondo (massimo $maxFolderDepth livelli).',
      );
    }

    String pathKey = '';
    String? parentId;

    for (final rawSegment in segments) {
      final segment = rawSegment.trim().isEmpty
          ? 'Senza nome'
          : rawSegment.trim();
      pathKey = pathKey.isEmpty
          ? segment.toLowerCase()
          : '$pathKey/${segment.toLowerCase()}';

      if (cache.containsKey(pathKey)) {
        parentId = cache[pathKey];
        continue;
      }

      final siblings = _siblingsOf(folders, parentId);
      FolderNode? existing;
      for (final node in siblings) {
        if (node.name.toLowerCase() == segment.toLowerCase()) {
          existing = node;
          break;
        }
      }

      final String resolvedId;
      if (existing != null) {
        resolvedId = existing.id;
      } else {
        final created = folders.addFolder(segment, parentId: parentId);
        resolvedId = created.id;
        onFolderCreated();
      }

      cache[pathKey] = resolvedId;
      if (cache.length > maxImportedFolders) {
        throw const FormatException(
          'Troppe cartelle da importare (massimo $maxImportedFolders).',
        );
      }
      parentId = resolvedId;
    }

    return parentId;
  }

  static List<FolderNode> _siblingsOf(
    FolderNotifier folders,
    String? parentId,
  ) {
    if (parentId == null) return folders.rootFolders;
    final parent = folders.findNode(parentId);
    return parent?.children ?? const [];
  }
}
