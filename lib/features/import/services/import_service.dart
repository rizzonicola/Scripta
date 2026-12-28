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

import 'package:uuid/uuid.dart';

import '../../../core/database/attachments_dao.dart';
import '../../attachments/attachment_constants.dart';
import '../../attachments/providers/attachment_services_provider.dart';
import '../../attachments/providers/attachments_provider.dart';
import '../../export/services/export_archive.dart' show noteMarkdownContent;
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
/// Esito completo di un commit di importazione: conteggi per tipo ed
/// esiti per elemento. Chi chiama deve poter dichiarare all'utente anche
/// ciò che NON è stato importato (DATA-08/09/13), non solo i successi.
typedef ImportCommitResult = ({
  int importedNotes,
  int importedFolders,
  int importedAttachments,
  int skippedDuplicates,
  int skippedAttachments,
  int markdownOverrides,
  List<String> warnings,
});

/// Esito della scrittura di un singolo allegato importato.
enum AttachmentImportOutcome {
  imported,

  /// Solo metadati, blob dichiarato sul server ma non verificabile da
  /// questo backup/account: riga ricreata in stato NON confermato
  /// (`upload_state = 2`), mai pushata come «sul server» finché l'utente
  /// non la ritenta/rimuove (review-02 P2-4). Va dichiarato nel riepilogo,
  /// non contato come importato pieno.
  importedUnverified,
  skippedDuplicate,
  skippedMissingBlob,
  failed,
}

/// Scrive un allegato importato nella cartella reale [folderId] (o alla
/// radice se `null`). Iniettata nel commit così i test la sostituiscono
/// senza store/DB reali.
typedef AttachmentImportSink = Future<AttachmentImportOutcome> Function(
  ImportAttachment attachment,
  String? folderId,
);

class ImportService {
  ImportService._();

  // ---- Limiti anti "zip bomb" / import fuori scala -------------------------
  // Uno ZIP (o una cartella) scelto dall'utente può essere malevolo o
  // semplicemente enorme: senza limiti un archivio piccolo che si espande a
  // gigabyte, o con milioni di voci, esaurirebbe memoria/CPU e bloccherebbe
  // l'app. Tutti i limiti sono verificati PRIMA di decomprimere/leggere il
  // contenuto (dimensioni dichiarate) e, dove possibile, anche dopo.
  // I tetti sono gli STESSI che l'esportazione verifica prima di produrre
  // un backup (DATA-06): un backup creato da Scripta deve poter essere
  // reimportato da Scripta, e se la libreria è oltre i tetti l'utente lo
  // scopre in esportazione, non al ripristino. Con gli allegati nel backup
  // (DATA-05) i vecchi tetti (100 MiB compressi / 200 MiB decompressi)
  // rendevano non ripristinabile qualunque libreria con qualche foto:
  // sono stati alzati a valori ancora limitati e dichiarati. La
  // decompressione avviene in memoria in un isolate dedicato, quindi
  // questi numeri sono anche il tetto di memoria dell'importazione:
  // alzarli oltre richiede un decoder in streaming, non un ritocco.
  static const int maxZipBytes = 256 * 1024 * 1024; // ZIP compresso: 256 MiB
  static const int maxZipEntries = 20000; // voci totali nell'archivio
  static const int maxImportedFiles =
      5000; // file .md/.markdown/.txt importabili
  static const int maxEntryBytes = 10 * 1024 * 1024; // singola nota: 10 MiB
  static const int maxTotalUncompressedBytes =
      512 * 1024 * 1024; // somma decompressa: 512 MiB
  static const int maxFolderDepth = 32;
  static const int maxImportedFolders = 5000;

  /// Singolo blob allegato: stesso tetto dichiarato nel manifest.
  static const int maxAttachmentBytes = BackupManifest.maxAttachmentBytes;
  static const int maxImportedAttachments = BackupManifest.maxItems;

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
    var loadingShown = true;
    _showLoadingDialog(context);
    try {
      final bundle = await extract();
      if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
      loadingShown = false;

      if (bundle.entries.isEmpty &&
          bundle.emptyFolderPaths.isEmpty &&
          bundle.attachments.isEmpty) {
        if (context.mounted) {
          _showSnack(context, 'Nessuna nota Markdown trovata da importare.');
        }
        return;
      }
      if (!context.mounted) return;

      // Reimport dello stesso backup (DATA-13): prima ogni nota veniva
      // duplicata in silenzio e la duplicazione si propagava via sync.
      // Se una parte delle note risulta già presente (stesso id del
      // manifest o stesso titolo+contenuto), la scelta è dell'utente.
      // null = nessuna scelta chiesta (nessuna nota duplicata): le note si
      // importano, gli allegati già presenti si saltano comunque per non
      // duplicarli in silenzio a ogni reimport. false = l'utente ha
      // scelto esplicitamente «importa come copie», anche per gli allegati.
      bool? skipDuplicates;
      final existingNotes = ref.read(notesProvider).notes;
      final duplicateCount = countDuplicateEntries(
        bundle.entries,
        existingNoteIds: {for (final n in existingNotes) n.id},
        existingNoteKeys: {
          for (final n in existingNotes) noteDuplicateKey(n.title, n.content),
        },
      );
      if (duplicateCount > 0) {
        final choice = await showDialog<String>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Note già presenti'),
            content: Text(
              '$duplicateCount note di questo backup sembrano già presenti '
              'nella libreria. Vuoi saltarle o importarle comunque come '
              'copie?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop('cancel'),
                child: const Text('Annulla importazione'),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop('copy'),
                child: const Text('Importa come copie'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop('skip'),
                child: const Text('Salta i duplicati'),
              ),
            ],
          ),
        );
        if (choice == null || choice == 'cancel' || !context.mounted) return;
        skipDuplicates = choice == 'skip';
      }

      // Impostazioni del backup (DATA-09): prima venivano applicate senza
      // chiedere, cambiando tema/lingua/layout di chi importava il backup
      // di un'altra installazione. Ora serve un consenso esplicito.
      var applySettings = false;
      if (bundle.settings != null) {
        final choice = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Impostazioni del backup'),
            content: const Text(
              'Questo backup contiene anche le impostazioni (tema, lingua, '
              'carattere, layout). Applicarle sostituisce quelle attuali.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('Mantieni le mie'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('Applica quelle del backup'),
              ),
            ],
          ),
        );
        if (!context.mounted) return;
        applySettings = choice ?? false;
      }

      _showLoadingDialog(context);
      loadingShown = true;
      final outcome = await _commitEntries(
        ref,
        bundle,
        skipDuplicates: skipDuplicates,
        applySettings: applySettings,
      );
      if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
      loadingShown = false;
      if (!context.mounted) return;

      final result = outcome.result;
      final summary = StringBuffer(
        'Importazione completata: ${result.importedNotes} note'
        '${result.importedFolders > 0 ? ', ${result.importedFolders} nuove cartelle' : ''}'
        '${result.importedAttachments > 0 ? ', ${result.importedAttachments} allegati' : ''}.',
      );
      final details = <String>[
        if (result.skippedDuplicates > 0)
          '${result.skippedDuplicates} note duplicate saltate.',
        if (result.skippedAttachments > 0)
          '${result.skippedAttachments} allegati non ripristinati '
              '(già presenti, file mancante o non valido).',
        if (result.markdownOverrides > 0)
          '${result.markdownOverrides} note differivano dai metadati del '
              'backup: è stato usato il testo dei file Markdown.',
        if (outcome.settingsApplied)
          'Impostazioni del backup applicate.'
        else if (outcome.settingsFailed)
          'Le impostazioni del backup non sono state applicate perché '
              'non valide.',
        ...bundle.warnings,
        ...result.warnings,
      ];
      if (details.isEmpty) {
        _showSnack(context, summary.toString());
      } else {
        // Con scarti o avvisi un messaggio transitorio non basta: l'utente
        // deve poter leggere cosa non è stato importato e perché.
        await showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Importazione completata'),
            content: SingleChildScrollView(
              child: Text('${summary.toString()}\n\n${details.join('\n')}'),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('OK'),
              ),
            ],
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        // Chiudi solo il dialog di caricamento, se è ancora aperto: un
        // errore durante i dialoghi di consenso non deve far saltare
        // una route dell'app.
        if (loadingShown) {
          Navigator.of(context, rootNavigator: true).pop();
        }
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
      final normalizedName = _normalizeManifestPath(rawName);
      final limit = normalizedName == backupManifestFileName
          ? maxManifestBytes
          : _isAttachmentBlobPath(normalizedName)
          ? maxAttachmentBytes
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
    final warnings = <String>[];
    var totalBytes = 0;

    void accountBytes(int length) {
      totalBytes += length;
      if (totalBytes > maxTotalUncompressedBytes) {
        throw FormatException(
          'Contenuto complessivo troppo grande (massimo ${_mb(maxTotalUncompressedBytes)} decompressi).',
        );
      }
    }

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
      accountBytes(contentBytes.length);
      // UTF-8 stretto: un manifest con byte invalidi è corrotto, e
      // sostituirli in silenzio potrebbe alterare titoli/contenuti.
      final String raw;
      try {
        raw = utf8.decode(contentBytes);
      } on FormatException {
        throw const FormatException(
          'Manifest del backup non valido: testo non UTF-8.',
        );
      }
      try {
        manifest = BackupManifest.decode(raw);
      } catch (e) {
        throw FormatException('Manifest del backup non valido: $e');
      }
      // Seconda guardia (la prima è dentro BackupManifest.fromJson, prima
      // della costruzione degli oggetti).
      if (manifest.folders.length > BackupManifest.maxItems ||
          manifest.notes.length > BackupManifest.maxItems ||
          manifest.attachments.length > maxImportedAttachments) {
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
      if (manifest.skippedAttachments > 0) {
        warnings.add(
          '${manifest.skippedAttachments} allegati del backup avevano '
          'metadati non validi e sono stati ignorati.',
        );
      }
      break;
    }

    final notesByPath = <String, BackupNote>{
      if (manifest != null)
        for (final note in manifest.notes)
          _normalizeManifestPath(note.path): note,
    };
    final matchedManifestPaths = <String>{};
    final blobsBySha = <String, Uint8List>{};
    var ignoredFiles = 0;
    var invalidUtf8Files = 0;

    for (final file in archive.files) {
      if (!file.isFile) continue;
      if (_normalizeManifestPath(file.name) == backupManifestFileName) {
        continue;
      }
      if (file.isSymbolicLink) {
        throw const FormatException(
          'Il backup contiene un collegamento simbolico non supportato.',
        );
      }

      // Blob di un allegato: `attachments/<sha256>`. Va raccolto prima
      // della mappa Markdown, che lo scarterebbe come "non è una nota"
      // (è esattamente ciò che fa una versione vecchia di Scripta, che
      // importa le note e ignora gli allegati).
      final normalizedName = _normalizeManifestPath(file.name);
      final blobMatch = _attachmentBlobPathPattern.firstMatch(normalizedName);
      if (blobMatch != null) {
        if (file.size > maxAttachmentBytes) {
          throw FormatException(
            'Un allegato del backup supera ${_mb(maxAttachmentBytes)}.',
          );
        }
        final contentBytes = file.content as List<int>;
        if (contentBytes.length > maxAttachmentBytes) {
          throw FormatException(
            'Un allegato del backup supera ${_mb(maxAttachmentBytes)}.',
          );
        }
        accountBytes(contentBytes.length);
        final sha = blobMatch.group(1)!;
        if (blobsBySha.containsKey(sha)) {
          warnings.add(
            'Il backup contiene più copie dello stesso allegato: '
            'ne è stata usata una sola.',
          );
        } else {
          blobsBySha[sha] = Uint8List.fromList(contentBytes);
        }
        continue;
      }

      // Difesa in profondità e rumore dei sistemi operativi: uno ZIP
      // malformato/malevole non deve poter referenziare percorsi fuori dalla
      // gerarchia che stiamo costruendo (path traversal, percorsi assoluti,
      // lettere di unità Windows) e gli ZIP di macOS portano con sé cartelle
      // di metadati. `null` = voce da ignorare. Qui si decide anche che le
      // note di `Non_Catalogate/` tornano alla radice (vedi import_parser).
      final location = mapZipEntryPath(file.name);
      if (location == null) {
        // Il rumore noto dei sistemi operativi non è una perdita da
        // segnalare; tutto il resto sì: un file ignorato in silenzio è
        // indistinguibile da un file importato (DATA-09).
        final lower = normalizedName.toLowerCase();
        final isOsNoise =
            lower.startsWith('__macosx/') ||
            lower.endsWith('/.ds_store') ||
            lower == '.ds_store' ||
            lower.endsWith('/thumbs.db') ||
            lower == 'thumbs.db' ||
            lower.split('/').last.startsWith('._');
        if (!isOsNoise) ignoredFiles++;
        continue;
      }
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
      accountBytes(contentBytes.length);
      final decoded = decodeImportedText(contentBytes);
      if (decoded.hadInvalidUtf8) invalidUtf8Files++;

      final manifestNote = notesByPath[normalizedName];
      if (manifestNote != null) matchedManifestPaths.add(normalizedName);
      entries.add(
        ImportEntry(
          folderPathSegments: location.folders,
          fileName: fileName,
          rawContent: decoded.text,
          manifestNote: manifestNote,
          hadInvalidUtf8: decoded.hadInvalidUtf8,
        ),
      );
    }

    // Note presenti nel manifest ma senza file Markdown (ZIP danneggiato,
    // file rinominato/cancellato a mano): prima sparivano in silenzio.
    // Il contenuto è nel manifest, quindi si recuperano da lì e si dichiara
    // il recupero nel riepilogo (DATA-09).
    var manifestOnlyNotes = 0;
    if (manifest != null) {
      for (final note in manifest.notes) {
        if (matchedManifestPaths.contains(_normalizeManifestPath(note.path))) {
          continue;
        }
        if (entries.length >= maxImportedFiles) {
          throw const FormatException(
            'Troppi file da importare (massimo $maxImportedFiles).',
          );
        }
        manifestOnlyNotes++;
        entries.add(
          ImportEntry(
            folderPathSegments: const [],
            fileName: note.path.split('/').last,
            rawContent: note.content,
            manifestNote: note,
            fromManifestOnly: true,
          ),
        );
      }
    }
    if (manifestOnlyNotes > 0) {
      warnings.add(
        '$manifestOnlyNotes note non avevano il file Markdown nel backup '
        'e sono state recuperate dai metadati del backup.',
      );
    }
    if (ignoredFiles > 0) {
      warnings.add(
        '$ignoredFiles file nello ZIP non sono note Markdown e sono '
        'stati ignorati.',
      );
    }
    if (invalidUtf8Files > 0) {
      warnings.add(
        '$invalidUtf8Files file non erano in formato UTF-8: alcuni '
        'caratteri possono essere stati sostituiti.',
      );
    }

    // Allegati: metadati del manifest + blob corrispondente, se presente
    // e della dimensione dichiarata. Un blob della dimensione sbagliata è
    // corrotto: meglio importare la sola riga (se il file è sul server) o
    // saltare l'allegato dichiarandolo, che promuovere byte sbagliati.
    // Il blob è deduplicato per hash in export: la lettura NON lo consuma
    // (review-02 P1-2), così ogni riga con lo stesso contenuto riceve i
    // byte; gli hash referenziati si tracciano a parte per dichiarare i
    // blob presenti nello ZIP ma non elencati nel manifest.
    final attachments = <ImportAttachment>[];
    final referencedShas = <String>{};
    var missingBlobs = 0;
    var corruptBlobs = 0;
    if (manifest != null) {
      for (final meta in manifest.attachments) {
        Uint8List? blob;
        if (meta.blobPath != null) {
          referencedShas.add(meta.sha256);
          blob = blobsBySha[meta.sha256];
          if (blob == null) {
            missingBlobs++;
          } else if (blob.length != meta.sizeBytes) {
            corruptBlobs++;
            blob = null;
          }
        }
        attachments.add(ImportAttachment(meta: meta, bytes: blob));
      }
    }
    if (missingBlobs > 0) {
      warnings.add(
        '$missingBlobs allegati erano elencati nel backup ma il loro file '
        'mancava nello ZIP.',
      );
    }
    if (corruptBlobs > 0) {
      warnings.add(
        '$corruptBlobs allegati avevano un file di dimensione diversa da '
        'quella dichiarata e non sono stati ripristinati dal backup.',
      );
    }
    final unreferencedBlobs = blobsBySha.keys
        .where((sha) => !referencedShas.contains(sha))
        .length;
    if (unreferencedBlobs > 0) {
      warnings.add(
        '$unreferencedBlobs file allegato nello ZIP non erano elencati '
        'nel backup e sono stati ignorati.',
      );
    }

    return ImportBundle(
      entries: entries,
      emptyFolderPaths: [
        if (manifest != null)
          for (final folder in manifest.folders) folder.path,
      ],
      settings: manifest?.settings,
      attachments: attachments,
      manifestFolders: manifest?.folders ?? const [],
      warnings: warnings,
    );
  }

  static String _normalizeManifestPath(String path) =>
      path.replaceAll('\\', '/').replaceFirst(RegExp(r'^\./'), '');

  static final RegExp _attachmentBlobPathPattern = RegExp(
    '^$backupAttachmentsDirName/([0-9a-f]{64})\$',
  );

  /// `true` se [path] è la voce blob di un allegato (`attachments/<sha256>`).
  /// Solo questa forma esatta gode del tetto per-allegato: un percorso
  /// arbitrario sotto `attachments/` resta soggetto al tetto delle note.
  static bool _isAttachmentBlobPath(String path) =>
      _attachmentBlobPathPattern.hasMatch(path);

  /// Decodifica UTF-8 dichiarando le sostituzioni (DATA-23): prima
  /// `allowMalformed: true` distruggeva in silenzio i caratteri non UTF-8
  /// (es. un file Latin-1 con accenti) e la corruzione si sincronizzava.
  /// Ora il testo viene comunque importato, ma [hadInvalidUtf8] permette
  /// di dirlo nel riepilogo.
  static ({String text, bool hadInvalidUtf8}) decodeImportedText(
    List<int> bytes,
  ) {
    try {
      return (text: utf8.decode(bytes), hadInvalidUtf8: false);
    } on FormatException {
      return (
        text: utf8.decode(bytes, allowMalformed: true),
        hadInvalidUtf8: true,
      );
    }
  }

  // ---------------------------------------------------------------------
  // Estrazione: cartella su filesystem
  // ---------------------------------------------------------------------

  /// Legge al massimo [limit] + 1 byte da [stream], poi annulla la lettura.
  /// Basta a distinguere un contenuto oltre il limite da uno valido senza
  /// fidarsi della dimensione dichiarata (che può cambiare fra il controllo e
  /// la lettura, o mentire del tutto).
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

      final decoded = decodeImportedText(bytes);
      entries.add(
        ImportEntry(
          folderPathSegments: location.folders,
          fileName: fileName,
          rawContent: decoded.text,
          hadInvalidUtf8: decoded.hadInvalidUtf8,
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

      final decoded = decodeImportedText(bytes);
      entries.add(
        ImportEntry(
          folderPathSegments: location.folders,
          fileName: fileName,
          rawContent: decoded.text,
          hadInvalidUtf8: decoded.hadInvalidUtf8,
        ),
      );
    }

    return entries;
  }

  // ---------------------------------------------------------------------
  // Commit: risolve/crea cartelle e inserisce le note in blocco
  // ---------------------------------------------------------------------

  static Future<
    ({ImportCommitResult result, bool settingsApplied, bool settingsFailed})
  >
  _commitEntries(
    WidgetRef ref,
    ImportBundle bundle, {
    required bool? skipDuplicates,
    required bool applySettings,
  }) async {
    final existingNotes = ref.read(notesProvider).notes;
    final result = await commitEntries(
      ref.read(folderProvider.notifier),
      ref.read(notesProvider.notifier),
      bundle.entries,
      emptyFolderPaths: bundle.emptyFolderPaths,
      manifestFolders: bundle.manifestFolders,
      attachments: bundle.attachments,
      attachmentSink: _attachmentSink(
        ref,
        skipDuplicates: skipDuplicates != false,
      ),
      existingNoteIds: {for (final n in existingNotes) n.id},
      existingNoteKeys: {
        for (final n in existingNotes) noteDuplicateKey(n.title, n.content),
      },
      skipDuplicates: skipDuplicates,
    );

    // L'import scrive direttamente su SQLite senza passare dai call site UI
    // che di solito notificano la sync: senza questo, note e cartelle
    // importate resterebbero locali fino al prossimo trigger casuale.
    if (result.importedNotes > 0 || result.importedFolders > 0) {
      ref.read(syncProvider.notifier).onFolderStructureChanged();
    }
    if (result.importedAttachments > 0) {
      ref.read(attachmentSyncBridgeProvider).notifyChanged();
      ref.read(syncProvider.notifier).onAttachmentsChanged();
    }

    // Le impostazioni sono parte del backup completo, ma si applicano solo
    // col consenso esplicito raccolto in [_runImport] (DATA-09).
    // `applyRemoteSettings` scrive le preferenze e NON le rimanda al
    // server: un import locale non deve sovrascrivere le impostazioni
    // dell'account senza che l'utente abbia scelto di sincronizzarle.
    var settingsApplied = false;
    var settingsFailed = false;
    final rawSettings = bundle.settings;
    if (applySettings && rawSettings != null) {
      try {
        final dto = UserSettingsDto.fromJson(
          Map<String, dynamic>.from(rawSettings),
        );
        await ref.read(settingsProvider.notifier).applyRemoteSettings(dto);
        settingsApplied = true;
      } catch (_) {
        // Un manifest di una versione futura può avere impostazioni con
        // campi sconosciuti: le note sono già importate, non buttiamo via
        // tutto per una preferenza. Ma il fallimento va dichiarato nel
        // riepilogo, non ingoiato con un messaggio di successo pieno.
        settingsFailed = true;
      }
    }
    return (
      result: result,
      settingsApplied: settingsApplied,
      settingsFailed: settingsFailed,
    );
  }

  /// Scrittura reale di un allegato importato: blob nello store
  /// content-addressed (con verifica di firma e hash da parte dello store
  /// stesso), poi riga nel DB come scrittura locale da sincronizzare.
  ///
  /// Regole per elemento, ognuna con esito dichiarato:
  ///  * stesso hash + stesso nome + stessa cartella già presente →
  ///    duplicato, saltato (stesso contenuto e nome in un'altra cartella
  ///    è un allegato distinto, review-02 P1-2);
  ///  * blob presente ma hash/dimensione diversi da quelli dichiarati →
  ///    fallito (mai promuovere byte sbagliati sotto un nome fidato);
  ///  * solo metadati e blob dichiarato sul server → riga ricreata in
  ///    stato NON verificato (`upload_state = 2`, esito
  ///    [AttachmentImportOutcome.importedUnverified]): il manifest non
  ///    registra server/account di provenienza, quindi dichiararla «sul
  ///    server» e pusharla creerebbe un allegato fantasma se il ripristino
  ///    avviene su un altro account o il blob è stato purgato (P2-4). In
  ///    stato 2 la riga attiva non entra nel push; l'auto-download per
  ///    hash può comunque recuperare il blob se esiste su questo server
  ///    (con verifica hash del download), ma la riga resta non confermata
  ///    finché l'utente non ritenta l'upload o la rimuove;
  ///  * solo metadati e blob mai arrivato sul server → saltato: ricreare
  ///    la riga fingerebbe un file che non esiste da nessuna parte.
  static AttachmentImportSink _attachmentSink(
    WidgetRef ref, {
    bool skipDuplicates = true,
  }) {
    final store = ref.read(attachmentStoreProvider);
    final dao = ref.read(attachmentsDaoProvider);
    String dedupeKey(String? folderId, String sha256, String name) =>
        '${folderId ?? ''}\u0000$sha256\u0000${name.toLowerCase()}';
    final existingKeys = <String>{
      for (final a in ref.read(attachmentsProvider).items)
        dedupeKey(a.folderId, a.sha256, a.name),
    };
    const uuid = Uuid();
    return (attachment, folderId) async {
      final meta = attachment.meta;
      final key = dedupeKey(folderId, meta.sha256, meta.name);
      if (skipDuplicates && existingKeys.contains(key)) {
        return AttachmentImportOutcome.skippedDuplicate;
      }

      final int uploadState;
      var unverified = false;
      final bytes = attachment.bytes;
      if (bytes != null) {
        // Lo store verifica che la firma dei byte corrisponda
        // all'estensione del nome: se il nome originale non ha
        // un'estensione coerente col MIME dichiarato, per l'ingest si
        // usa un nome sintetico coerente; la riga conserva il nome vero.
        var ingestName = meta.name;
        if (mimeForFileName(ingestName) != meta.mime) {
          final extension = kAttachmentExtensionToMime.entries
              .firstWhere((e) => e.value == meta.mime)
              .key;
          ingestName = 'allegato.$extension';
        }
        try {
          final result = await store.ingestStream(
            source: Stream.value(bytes),
            fileName: ingestName,
            maxBytes: maxAttachmentBytes,
          );
          if (result.sha256 != meta.sha256 ||
              result.sizeBytes != meta.sizeBytes ||
              result.mime != meta.mime) {
            return AttachmentImportOutcome.failed;
          }
        } catch (_) {
          return AttachmentImportOutcome.failed;
        }
        // Prima il blob, poi la riga nel push di sync: da caricare.
        uploadState = 1;
      } else if (meta.uploadState == 0) {
        // Dichiarato sul server dal backup, ma non verificato su QUESTO
        // server/account: mai ricrearlo come confermato (P2-4).
        uploadState = 2;
        unverified = true;
      } else {
        return AttachmentImportOutcome.skippedMissingBlob;
      }

      final now = DateTime.now().toUtc().millisecondsSinceEpoch;
      try {
        await dao.insert(
          AttachmentRow(
            id: uuid.v4(),
            name: meta.name,
            folderId: folderId,
            kind: meta.kind,
            mime: meta.mime,
            sizeBytes: meta.sizeBytes,
            sha256: meta.sha256,
            isFavorite: meta.isFavorite,
            isPinned: meta.isPinned,
            createdAt: meta.createdAt?.toUtc().millisecondsSinceEpoch ?? now,
            updatedAt: meta.updatedAt?.toUtc().millisecondsSinceEpoch ?? now,
            deletedAt: null,
            uploadState: uploadState,
          ),
        );
      } catch (_) {
        return AttachmentImportOutcome.failed;
      }
      existingKeys.add(key);
      return unverified
          ? AttachmentImportOutcome.importedUnverified
          : AttachmentImportOutcome.imported;
    };
  }

  /// Chiave di duplicazione di una nota: titolo + contenuto esatti.
  static String noteDuplicateKey(String title, String content) =>
      '$title\u0000$content';

  /// Titolo/contenuto effettivi di una voce importata.
  ///
  /// Con manifest: se il file Markdown è esattamente ciò che
  /// l'esportazione avrebbe scritto per quella nota, vince il manifest
  /// (titolo e contenuto esatti, inclusi i caratteri che un nome di file
  /// non può contenere). Se il Markdown differisce — l'utente lo ha
  /// modificato dentro lo ZIP, flusso naturale di un backup "aperto" —
  /// vince il Markdown, come già dichiarava il commento in
  /// `import_parser.dart`, e la divergenza viene contata per il
  /// riepilogo invece di scartare le modifiche in silenzio (DATA-09).
  static ({String title, String content, bool markdownOverride})
  effectiveNoteText(ImportEntry entry) {
    final manifest = entry.manifestNote;
    if (manifest == null) {
      final parsed = parseNoteFile(entry.rawContent, entry.fileName);
      return (
        title: parsed.title,
        content: parsed.content,
        markdownOverride: false,
      );
    }
    if (entry.fromManifestOnly) {
      return (
        title: manifest.title,
        content: manifest.content,
        markdownOverride: false,
      );
    }
    final expectedRaw = noteMarkdownContent(manifest.title, manifest.content);
    if (normalizeImportedText(entry.rawContent) ==
        normalizeImportedText(expectedRaw)) {
      return (
        title: manifest.title,
        content: manifest.content,
        markdownOverride: false,
      );
    }
    final parsed = parseNoteFile(entry.rawContent, entry.fileName);
    if (parsed.content == manifest.content && parsed.title == manifest.title) {
      return (
        title: manifest.title,
        content: manifest.content,
        markdownOverride: false,
      );
    }
    return (
      title: parsed.title,
      content: parsed.content,
      markdownOverride: true,
    );
  }

  /// Quante voci risultano già presenti nella libreria (stesso id del
  /// manifest, o stesso titolo+contenuto effettivo). Pura e testabile.
  static int countDuplicateEntries(
    List<ImportEntry> entries, {
    required Set<String> existingNoteIds,
    required Set<String> existingNoteKeys,
  }) {
    var count = 0;
    for (final entry in entries) {
      if (_isDuplicate(entry, existingNoteIds, existingNoteKeys)) count++;
    }
    return count;
  }

  static bool _isDuplicate(
    ImportEntry entry,
    Set<String> existingNoteIds,
    Set<String> existingNoteKeys,
  ) {
    final manifestId = entry.manifestNote?.id ?? '';
    if (manifestId.isNotEmpty && existingNoteIds.contains(manifestId)) {
      return true;
    }
    final effective = effectiveNoteText(entry);
    return existingNoteKeys.contains(
      noteDuplicateKey(effective.title, effective.content),
    );
  }

  /// Materializza [entries] in cartelle e note. Riceve i due notifier invece
  /// di un `WidgetRef` così anche i test lo usano con DAO finti, senza UI.
  ///
  /// Ordine e atomicità (DATA-08): tutti i limiti sono validati PRIMA di
  /// creare qualsiasi cosa; le cartelle vengono create e la loro coda di
  /// scrittura viene ATTESA prima di inserire le note (prima le note
  /// potevano committare verso cartelle non ancora scritte su disco:
  /// chiusura dell'app in mezzo = note orfane); le note entrano in un
  /// unico batch; gli allegati sono per-elemento con esito contato, così
  /// un allegato rotto non fa fallire né sparire il resto.
  static Future<ImportCommitResult> commitEntries(
    FolderNotifier folders,
    NotesNotifier notes,
    List<ImportEntry> entries, {
    List<String> emptyFolderPaths = const [],
    List<BackupFolder> manifestFolders = const [],
    List<ImportAttachment> attachments = const [],
    AttachmentImportSink? attachmentSink,
    Set<String> existingNoteIds = const {},
    Set<String> existingNoteKeys = const {},
    // Tri-stato: true = salta i duplicati (note e allegati); false =
    // scelta esplicita «importa come copie» (anche allegati); null =
    // nessuna scelta chiesta: note importate, allegati già presenti o
    // ripetuti nel backup saltati per non duplicarli in silenzio.
    bool? skipDuplicates,
  }) async {
    final warnings = <String>[];
    if (entries.isEmpty &&
        emptyFolderPaths.isEmpty &&
        manifestFolders.isEmpty &&
        attachments.isEmpty) {
      return (
        importedNotes: 0,
        importedFolders: 0,
        importedAttachments: 0,
        skippedDuplicates: 0,
        skippedAttachments: 0,
        markdownOverrides: 0,
        warnings: warnings,
      );
    }

    // ---- Validazione completa prima di qualsiasi scrittura -------------
    if (manifestFolders.length > maxImportedFolders) {
      throw const FormatException(
        'Troppe cartelle da importare (massimo $maxImportedFolders).',
      );
    }
    if (attachments.length > maxImportedAttachments) {
      throw const FormatException(
        'Troppi allegati da importare (massimo $maxImportedAttachments).',
      );
    }
    final useManifestTree = manifestFolders.isNotEmpty;
    if (!useManifestTree) {
      // Conta i percorsi-cartella distinti (prefissi inclusi) che il
      // commit creerebbe: il superamento va rilevato ora, non a metà
      // commit dopo aver già creato cartelle.
      final distinctPaths = <String>{};
      void accountPath(List<String> segments) {
        if (segments.length > maxFolderDepth) {
          throw const FormatException(
            'Percorso troppo profondo (massimo $maxFolderDepth livelli).',
          );
        }
        var prefix = '';
        for (final segment in segments) {
          final normalized = segment.trim().isEmpty
              ? 'senza nome'
              : segment.trim().toLowerCase();
          prefix = prefix.isEmpty ? normalized : '$prefix/$normalized';
          distinctPaths.add(prefix);
        }
      }

      for (final path in emptyFolderPaths) {
        accountPath(path.split('/').where((s) => s.trim().isNotEmpty).toList());
      }
      for (final entry in entries) {
        accountPath(entry.folderPathSegments);
      }
      if (distinctPaths.length > maxImportedFolders) {
        throw const FormatException(
          'Troppe cartelle da importare (massimo $maxImportedFolders).',
        );
      }
    }

    // ---- Cartelle --------------------------------------------------------
    var importedFolders = 0;
    final folderIdByPath = <String, String?>{};
    final realFolderIdByManifestId = <String, String>{};

    if (useManifestTree) {
      importedFolders += _createManifestFolders(
        folders,
        manifestFolders,
        realFolderIdByManifestId,
        warnings,
      );
    } else {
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
    }

    var notesWithUnknownFolder = 0;
    String? resolveEntryFolder(ImportEntry entry) {
      final manifest = entry.manifestNote;
      if (useManifestTree && manifest != null) {
        final manifestFolderId = manifest.folderId;
        if (manifestFolderId == null) return null;
        final real = realFolderIdByManifestId[manifestFolderId];
        if (real != null) return real;
        notesWithUnknownFolder++;
        return null;
      }
      return _ensureFolderPath(
        folders,
        entry.folderPathSegments,
        folderIdByPath,
        onFolderCreated: () => importedFolders++,
      );
    }

    // Risolvi le cartelle di tutte le note PRIMA di scrivere: così anche
    // le cartelle create dai percorsi sono in coda prima del flush.
    final entryFolderIds = [
      for (final entry in entries) resolveEntryFolder(entry),
    ];
    if (notesWithUnknownFolder > 0) {
      warnings.add(
        '$notesWithUnknownFolder note facevano riferimento a una cartella '
        'assente dal backup e sono state importate alla radice.',
      );
    }

    // Le scritture cartella sono accodate in modo asincrono dal provider:
    // vanno attese e confermate su disco prima che le note le referenzino.
    await folders.flushPendingWrites();

    // ---- Note ------------------------------------------------------------
    final notesToImport = <ImportedNote>[];
    var skippedDuplicates = 0;
    var markdownOverrides = 0;
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      if (skipDuplicates == true &&
          _isDuplicate(entry, existingNoteIds, existingNoteKeys)) {
        skippedDuplicates++;
        continue;
      }
      final effective = effectiveNoteText(entry);
      if (effective.markdownOverride) markdownOverrides++;
      final manifest = entry.manifestNote;
      notesToImport.add(
        ImportedNote(
          title: effective.title,
          content: effective.content,
          folderId: entryFolderIds[i],
          createdAt: manifest?.createdAt,
          updatedAt: manifest?.updatedAt,
          isFavorite: manifest?.isFavorite ?? false,
          isPinned: manifest?.isPinned ?? false,
          orderIndex: manifest?.orderIndex,
        ),
      );
    }
    final importedNotes = await notes.importNotesBulkDetailed(notesToImport);

    // ---- Allegati ----------------------------------------------------------
    var importedAttachments = 0;
    var skippedAttachments = 0;
    if (attachments.isNotEmpty) {
      if (attachmentSink == null) {
        skippedAttachments = attachments.length;
        warnings.add(
          '${attachments.length} allegati del backup non sono stati '
          'importati in questo contesto.',
        );
      } else {
        final seenKeys = <String>{};
        var attachmentsWithUnknownFolder = 0;
        var unverifiedAttachments = 0;
        for (final attachment in attachments) {
          final meta = attachment.meta;
          String? folderId;
          if (useManifestTree && meta.folderId != null) {
            folderId = realFolderIdByManifestId[meta.folderId];
            if (folderId == null) attachmentsWithUnknownFolder++;
          }
          // La chiave include la cartella REALE (P1-2): stesso contenuto
          // e stesso nome in due cartelle sono due allegati distinti.
          // Senza scelta esplicita «copie» i duplicati interni si saltano.
          final key =
              '${folderId ?? ''}\u0000${meta.sha256}\u0000'
              '${meta.name.toLowerCase()}';
          if (skipDuplicates != false && !seenKeys.add(key)) {
            skippedAttachments++;
            continue;
          }
          seenKeys.add(key);
          final outcome = await attachmentSink(attachment, folderId);
          if (outcome == AttachmentImportOutcome.imported) {
            importedAttachments++;
          } else if (outcome ==
              AttachmentImportOutcome.importedUnverified) {
            importedAttachments++;
            unverifiedAttachments++;
          } else {
            skippedAttachments++;
          }
        }
        if (unverifiedAttachments > 0) {
          warnings.add(
            '$unverifiedAttachments allegati sono stati ripristinati solo '
            'come metadati non verificati: il backup li dichiarava sul '
            'server, ma il file non era nel backup e non è stato '
            'confermato su questo account. Non verranno sincronizzati '
            'come presenti sul server; reimporta un backup con i file '
            'per ripristinarli davvero.',
          );
        }
        if (attachmentsWithUnknownFolder > 0) {
          warnings.add(
            '$attachmentsWithUnknownFolder allegati facevano riferimento '
            'a una cartella assente dal backup e sono stati importati '
            'alla radice.',
          );
        }
      }
    }

    return (
      importedNotes: importedNotes,
      importedFolders: importedFolders,
      importedAttachments: importedAttachments,
      skippedDuplicates: skippedDuplicates,
      skippedAttachments: skippedAttachments,
      markdownOverrides: markdownOverrides,
      warnings: warnings,
    );
  }

  /// Ricostruisce la gerarchia dal manifest (id/parentId/nome veri,
  /// DATA-10) invece che dai percorsi ZIP: due cartelle sorelle omonime
  /// restano due cartelle, e una cartella chiamata `Non_Catalogate` resta
  /// una cartella vera. Una cartella esistente con lo stesso nome allo
  /// stesso livello viene riusata (reimport), ma ogni cartella esistente
  /// può essere "reclamata" da una sola cartella del manifest: la seconda
  /// omonima ne crea una nuova distinta.
  static int _createManifestFolders(
    FolderNotifier folders,
    List<BackupFolder> manifestFolders,
    Map<String, String> realFolderIdByManifestId,
    List<String> warnings,
  ) {
    final byId = <String, BackupFolder>{
      for (final folder in manifestFolders)
        if (folder.id.isNotEmpty) folder.id: folder,
    };

    // Profondità con protezione dai cicli: un parentId ciclico o ignoto
    // aggancia la cartella alla radice invece di perderla o loopare.
    int depthOf(BackupFolder folder) {
      var depth = 0;
      var current = folder;
      final seen = <String>{};
      while (current.parentId != null && seen.add(current.id)) {
        final parent = byId[current.parentId];
        if (parent == null) break;
        depth++;
        current = parent;
      }
      return depth;
    }

    // Profondità precalcolate una volta: calcolarle nel comparatore
    // renderebbe l'ordinamento quadratico su un manifest ostile con
    // migliaia di cartelle in catena.
    final depths = <BackupFolder, int>{
      for (final folder in manifestFolders) folder: depthOf(folder),
    };
    // Validazione COMPLETA prima di creare qualsiasi cartella (P2-7):
    // controllare dentro il loop lasciava un import parziale (cartelle
    // superficiali create, poi errore) contro la promessa del commit.
    if (depths.values.any((depth) => depth > maxFolderDepth)) {
      throw const FormatException(
        'Percorso troppo profondo (massimo $maxFolderDepth livelli).',
      );
    }
    final ordered = [...manifestFolders]
      ..sort((a, b) => depths[a]!.compareTo(depths[b]!));
    final claimedExistingIds = <String>{};
    final createdIds = <String>{};
    var created = 0;
    var orphaned = 0;

    for (final folder in ordered) {
      String? parentRealId;
      if (folder.parentId != null) {
        parentRealId = realFolderIdByManifestId[folder.parentId];
        if (parentRealId == null) orphaned++;
      }
      final name = folder.name.trim().isEmpty
          ? 'Senza nome'
          : folder.name.trim();
      FolderNode? existing;
      for (final node in _siblingsOf(folders, parentRealId)) {
        if (node.name.toLowerCase() == name.toLowerCase() &&
            !claimedExistingIds.contains(node.id) &&
            !createdIds.contains(node.id)) {
          existing = node;
          break;
        }
      }
      final String realId;
      if (existing != null) {
        realId = existing.id;
        claimedExistingIds.add(realId);
      } else {
        realId = folders.addFolder(name, parentId: parentRealId).id;
        createdIds.add(realId);
        created++;
      }
      if (folder.id.isNotEmpty) {
        realFolderIdByManifestId[folder.id] = realId;
      }
    }
    if (orphaned > 0) {
      warnings.add(
        '$orphaned cartelle del backup facevano riferimento a una '
        'cartella genitore assente e sono state importate alla radice.',
      );
    }
    return created;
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
