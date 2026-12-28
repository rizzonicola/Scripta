import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute, visibleForTesting;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/services/backup_manifest.dart';
import '../../attachments/models/attachment_model.dart';
import '../../attachments/providers/attachment_services_provider.dart';
import '../../attachments/providers/attachments_provider.dart';
import '../../folders/models/folder_node.dart';
import '../../folders/providers/folder_provider.dart';
import '../../notes/models/note_model.dart';
import '../../notes/providers/notes_provider.dart';
import '../../import/services/import_service.dart' show ImportService;
import '../../settings/providers/settings_provider.dart';
import 'export_archive.dart';

typedef _SaveResult = ({bool saved, String? fallbackPath});

class ExportService {
  static String _sanitizeFileName(String name) => sanitizeFileName(name);

  /// Dati minimi di una nota per l'archivio (vedi [ExportNote]).
  static ExportNote _toExportNote(NoteModel n) => (
    id: n.id,
    title: n.title,
    content: n.content,
    folderId: n.folderId,
    isFavorite: n.isFavorite,
    isPinned: n.isPinned,
    orderIndex: n.orderIndex,
    createdAtMs: n.createdAt.toUtc().millisecondsSinceEpoch,
    updatedAtMs: n.updatedAt.toUtc().millisecondsSinceEpoch,
  );

  /// Le preferenze di aspetto viaggiano solo nel backup completo. Il formato
  /// è lo stesso DTO usato dalla sync, così import/export non divergono.
  static Map<String, Object?> _settingsSnapshot(WidgetRef ref) {
    return encodeUserSettings(ref.read(settingsProvider)).toJson();
  }

  /// Helper to save file across platforms with native picker and Android SAF support
  static Future<_SaveResult> _saveExportFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    required String dialogTitle,
  }) async {
    try {
      final uri = await FilePicker.saveFile(
        dialogTitle: dialogTitle,
        fileName: fileName,
        bytes: bytes,
        mimeType: mimeType,
      );
      return (saved: uri != null, fallbackPath: null);
    } catch (_) {
      // Se il picker di sistema non è disponibile, il fallback resta nella
      // directory privata dell'app: mai storage esterno condiviso o
      // app-specific, dove un backup non cifrato sarebbe leggibile da altre
      // app (SEC-03). Il percorso viene mostrato all'utente.
      if (Platform.isAndroid || Platform.isIOS) {
        final dir = await getApplicationDocumentsDirectory();
        final file = await uniqueFallbackFile(dir, fileName);
        await file.writeAsBytes(bytes, flush: true);
        return (saved: true, fallbackPath: file.path);
      }
      rethrow;
    }
  }

  /// Nome univoco nel fallback, per non sovrascrivere un export precedente.
  @visibleForTesting
  static Future<File> uniqueFallbackFile(Directory dir, String fileName) async {
    final dot = fileName.lastIndexOf('.');
    final base = dot > 0 ? fileName.substring(0, dot) : fileName;
    final extension = dot > 0 ? fileName.substring(dot) : '';
    var candidate = File('${dir.path}/$fileName');
    var suffix = 2;
    while (await candidate.exists()) {
      candidate = File('${dir.path}/$base-$suffix$extension');
      suffix++;
    }
    return candidate;
  }

  static String _successMessage(String message, String? fallbackPath) =>
      fallbackPath == null
      ? message
      : '$message\nFile salvato in: $fallbackPath';

  /// Attende che lo stato da esportare sia quello confermato (DATA-12).
  ///
  /// Prima l'esportazione leggeva `state.notes`/cartelle così com'erano:
  /// lanciata subito all'avvio, prima che il DB avesse caricato, produceva
  /// un backup vuoto o parziale con messaggio di successo. Ora attende il
  /// caricamento iniziale di cartelle e note, scarica su disco le
  /// scritture in debounce/coda e carica gli allegati; se il caricamento
  /// non si completa entro il timeout, fallisce con un errore esplicito
  /// invece di esportare un sottoinsieme silenzioso.
  static Future<void> _awaitConfirmedState(WidgetRef ref) async {
    const timeout = Duration(seconds: 15);
    final folders = ref.read(folderProvider.notifier);
    await folders.ready.timeout(timeout);
    // «Caricamento terminato» non basta: se è terminato con errore lo
    // stato può essere vuoto/parziale e il backup non sarebbe completo
    // (review-02 P2-6).
    if (folders.initialLoadFailed) {
      throw StateError(
        'Caricamento delle cartelle fallito: esportazione annullata '
        'per non produrre un backup parziale.',
      );
    }
    final notes = ref.read(notesProvider.notifier);
    final deadline = DateTime.now().add(timeout);
    while (!notes.initialLoadComplete) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError(
          'Caricamento delle note non completato: esportazione annullata '
          'per non produrre un backup parziale.',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (notes.initialLoadFailed) {
      throw StateError(
        'Caricamento delle note fallito: esportazione annullata '
        'per non produrre un backup parziale.',
      );
    }
    await notes.flushPendingSaves();
    await folders.flushPendingWrites();
    if (!ref.read(attachmentsProvider).loaded) {
      await ref.read(attachmentsProvider.notifier).load().timeout(timeout);
    }
    if (!ref.read(attachmentsProvider).loaded) {
      throw StateError(
        'Caricamento degli allegati non completato: esportazione '
        'annullata per non produrre un backup parziale.',
      );
    }
  }

  /// Allegati da includere, con il contenuto del blob quando è presente
  /// sul dispositivo. Un blob assente viaggia come soli metadati e viene
  /// contato tra i mancanti nel risultato; un blob presente ma di
  /// dimensione/hash diversi da quelli dichiarati viene contato tra i
  /// corrotti (la verifica dell'hash è in `export_archive.dart`, ultimo
  /// cancello prima di scrivere lo ZIP). In entrambi i casi il messaggio
  /// finale lo dichiara.
  static Future<List<ExportAttachment>> _gatherAttachments(
    WidgetRef ref, {
    Set<String>? onlyFolderIds,
  }) async {
    final store = ref.read(attachmentStoreProvider);
    final items = ref.read(attachmentsProvider).items;
    final result = <ExportAttachment>[];
    // Blob deduplicati per hash: lo stesso file si legge una volta sola
    // anche se più righe lo referenziano.
    final bytesBySha = <String, Uint8List?>{};
    for (final item in items) {
      if (onlyFolderIds != null &&
          (item.folderId == null || !onlyFolderIds.contains(item.folderId))) {
        continue;
      }
      Uint8List? bytes;
      if (bytesBySha.containsKey(item.sha256)) {
        bytes = bytesBySha[item.sha256];
      } else if (await store.exists(item.sha256)) {
        final file = await store.fileFor(item.sha256);
        // Oltre il tetto per-allegato non si legge in RAM: un segnaposto
        // non nullo basta a farlo contare come corrotto/non importabile.
        bytes = await file.length() > ImportService.maxAttachmentBytes
            ? Uint8List(0)
            : await file.readAsBytes();
        bytesBySha[item.sha256] = bytes;
      } else {
        bytesBySha[item.sha256] = null;
      }
      // Dimensione diversa da quella dichiarata per QUESTA riga: passa i
      // byte comunque, così l'archivio lo conta come corrotto e non come
      // «non presente sul dispositivo».
      result.add(_toExportAttachment(item, bytes));
    }
    return result;
  }

  static ExportAttachment _toExportAttachment(
    AttachmentModel a,
    Uint8List? bytes,
  ) => (
    id: a.id,
    name: a.name,
    folderId: a.folderId,
    kind: a.kind.toWire(),
    mime: a.mime,
    sizeBytes: a.sizeBytes,
    sha256: a.sha256,
    isFavorite: a.isFavorite,
    isPinned: a.isPinned,
    createdAtMs: a.createdAt.toUtc().millisecondsSinceEpoch,
    updatedAtMs: a.updatedAt.toUtc().millisecondsSinceEpoch,
    uploadState: a.uploadState.value,
    bytes: bytes,
  );

  /// Problemi che renderebbero il backup NON reimportabile da Scripta
  /// (DATA-06), stimati prima di costruire lo ZIP dai conteggi e dalle
  /// dimensioni dichiarate. Vuota = nessun problema noto. Il controllo
  /// esatto sulle dimensioni reali avviene dopo la costruzione in
  /// [_resultWarnings].
  static List<String> _preflightLimitProblems({
    required List<ExportNote> notes,
    required int folderCount,
    required List<AttachmentModel> attachments,
  }) {
    final problems = <String>[];
    if (notes.length > ImportService.maxImportedFiles) {
      problems.add(
        '${notes.length} note superano il massimo di '
        '${ImportService.maxImportedFiles} note importabili.',
      );
    }
    if (folderCount > ImportService.maxImportedFolders) {
      problems.add(
        '$folderCount cartelle superano il massimo di '
        '${ImportService.maxImportedFolders} cartelle importabili.',
      );
    }
    if (attachments.length > ImportService.maxImportedAttachments) {
      problems.add(
        '${attachments.length} allegati superano il massimo di '
        '${ImportService.maxImportedAttachments} allegati importabili.',
      );
    }
    var oversizedNotes = 0;
    var estimatedTextBytes = 0;
    for (final note in notes) {
      // Il testo viaggia due volte (Markdown + manifest): la stima conta
      // entrambe, in byte UTF-8 approssimati dai caratteri (il controllo
      // esatto è a ZIP costruito).
      final approxBytes = (note.title.length + note.content.length) * 2;
      estimatedTextBytes += approxBytes;
      if (note.content.length > ImportService.maxEntryBytes ~/ 4 &&
          utf8.encode(note.content).length > ImportService.maxEntryBytes) {
        oversizedNotes++;
      }
    }
    if (oversizedNotes > 0) {
      problems.add(
        '$oversizedNotes note superano i '
        '${ImportService.maxEntryBytes ~/ (1024 * 1024)} MiB per nota '
        'accettati in importazione.',
      );
    }
    var attachmentBytes = 0;
    var oversizedAttachments = 0;
    final seenShas = <String>{};
    for (final a in attachments) {
      if (a.sizeBytes > BackupManifest.maxAttachmentBytes) {
        oversizedAttachments++;
      }
      if (seenShas.add(a.sha256)) attachmentBytes += a.sizeBytes;
    }
    if (oversizedAttachments > 0) {
      problems.add(
        '$oversizedAttachments allegati superano i '
        '${BackupManifest.maxAttachmentBytes ~/ (1024 * 1024)} MiB per '
        'allegato accettati in importazione.',
      );
    }
    final estimatedTotal = estimatedTextBytes + attachmentBytes;
    if (estimatedTotal > ImportService.maxTotalUncompressedBytes) {
      problems.add(
        'La dimensione stimata del backup '
        '(~${estimatedTotal ~/ (1024 * 1024)} MiB) supera i '
        '${ImportService.maxTotalUncompressedBytes ~/ (1024 * 1024)} MiB '
        'decompressi accettati in importazione.',
      );
    }
    return problems;
  }

  /// Avvisi esatti sul backup appena costruito: limiti di reimportazione
  /// superati e allegati senza contenuto. Un backup oltre i limiti viene
  /// comunque salvato (i file restano estraibili a mano), ma l'utente deve
  /// saperlo ora, non al ripristino (DATA-05/06).
  static List<String> _resultWarnings(ZipResult result) {
    final warnings = <String>[];
    if (result.missingBlobCount > 0) {
      warnings.add(
        '${result.missingBlobCount} allegati sono stati inclusi senza il '
        'file, perché non è presente su questo dispositivo: nel backup ci '
        'sono solo i loro dati (nome, cartella). Al ripristino verranno '
        'ricreati come metadati non verificati, non come file presenti '
        'sul server.',
      );
    }
    if (result.corruptBlobCount > 0) {
      warnings.add(
        '${result.corruptBlobCount} allegati avevano un file su questo '
        'dispositivo che non corrisponde a dimensione/hash dichiarati '
        '(possibile corruzione): il file NON è stato incluso nel backup, '
        'ci sono solo i loro dati (nome, cartella).',
      );
    }
    if (result.bytes.length > ImportService.maxZipBytes ||
        result.uncompressedBytes > ImportService.maxTotalUncompressedBytes) {
      warnings.add(
        'Questo backup supera i limiti di importazione di Scripta '
        '(${result.bytes.length ~/ (1024 * 1024)} MiB compressi, '
        '${result.uncompressedBytes ~/ (1024 * 1024)} MiB decompressi): '
        'Scripta lo rifiuterebbe in reimportazione. I file restano '
        'estraibili a mano dallo ZIP.',
      );
    }
    return warnings;
  }

  /// Chiede conferma quando l'esportazione produrrebbe un backup non
  /// reimportabile o vuoto. `true` = procedere comunque.
  static Future<bool> _confirmProceed(
    BuildContext context, {
    required String title,
    required String message,
  }) async {
    final choice = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(message)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Annulla'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Esporta comunque'),
          ),
        ],
      ),
    );
    return choice ?? false;
  }

  /// Messaggio finale: snackbar se è andato tutto liscio, dialogo da
  /// leggere se ci sono avvisi (allegati senza file, limiti superati).
  static Future<void> _reportExport(
    BuildContext context,
    String message,
    List<String> warnings,
  ) async {
    if (!context.mounted) return;
    if (warnings.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
      );
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Esportazione completata con avvisi'),
        content: SingleChildScrollView(
          child: Text('$message\n\n${warnings.join('\n\n')}'),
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

  /// Export a single note as Markdown (.md)
  static Future<void> exportNoteAsMarkdown(
    BuildContext context,
    NoteModel note,
  ) async {
    final title = note.title.trim().isEmpty
        ? 'Nota_senza_titolo'
        : note.title.trim();
    final fileName = '${_sanitizeFileName(title)}.md';

    final bytes = Uint8List.fromList(
      utf8.encode(noteMarkdownContent(note.title, note.content)),
    );

    try {
      final saveResult = await _saveExportFile(
        fileName: fileName,
        bytes: bytes,
        mimeType: 'text/markdown',
        dialogTitle: 'Esporta nota come Markdown',
      );

      if (saveResult.saved && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              _successMessage(
                'Nota esportata con successo ($fileName)',
                saveResult.fallbackPath,
              ),
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Errore durante l\'esportazione: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  /// Export a folder and all its subfolders and notes as a ZIP archive,
  /// inclusi gli allegati che stanno in quelle cartelle.
  static Future<void> exportFolderAsZip(
    BuildContext context,
    WidgetRef ref,
    FolderNode rootFolder,
  ) async {
    final folderName = _sanitizeFileName(rootFolder.name);
    final zipFileName = '$folderName.zip';

    try {
      await _awaitConfirmedState(ref);
      if (!context.mounted) return;
      final allNotes = ref.read(notesProvider).notes;

      // Solo le note del sottoalbero (e solo i campi che servono) vengono
      // inviate all'isolate: prima partiva l'intera collezione.
      final folders = flattenFolderTree([rootFolder]);
      final subtreeIds = {for (final f in folders) f.id};
      final notes = [
        for (final n in allNotes)
          if (n.folderId != null && subtreeIds.contains(n.folderId))
            _toExportNote(n),
      ];
      final attachmentModels = [
        for (final a in ref.read(attachmentsProvider).items)
          if (a.folderId != null && subtreeIds.contains(a.folderId)) a,
      ];

      final problems = _preflightLimitProblems(
        notes: notes,
        folderCount: folders.length,
        attachments: attachmentModels,
      );
      if (problems.isNotEmpty) {
        final proceed = await _confirmProceed(
          context,
          title: 'Backup oltre i limiti di importazione',
          message:
              '${problems.join('\n')}\n\nLo ZIP verrà creato, ma Scripta '
              'potrebbe rifiutarlo in reimportazione.',
        );
        if (!proceed || !context.mounted) return;
      }

      final attachments = await _gatherAttachments(
        ref,
        onlyFolderIds: subtreeIds,
      );

      // Codifica ZIP CPU-bound eseguita su isolate dedicato (vedi
      // `buildNotesZipWithAttachments`): non blocca il thread della UI.
      final result = await compute(buildNotesZipWithAttachments, (
        request: (folders: folders, notes: notes, settings: null),
        attachments: attachments,
      ));

      final saveResult = await _saveExportFile(
        fileName: zipFileName,
        bytes: result.bytes,
        mimeType: 'application/zip',
        dialogTitle: 'Esporta cartella come ZIP',
      );

      if (saveResult.saved && context.mounted) {
        await _reportExport(
          context,
          _successMessage(
            'Cartella esportata con successo (${result.noteCount} note'
            '${result.attachmentCount > 0 ? ' e ${result.attachmentCount} allegati' : ''} '
            'in $zipFileName)',
            saveResult.fallbackPath,
          ),
          _resultWarnings(result),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Errore durante l\'esportazione ZIP: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  /// Backup completo ZIP: tutte le note, le cartelle, gli allegati (con il
  /// contenuto dei file presenti sul dispositivo) e le impostazioni.
  static Future<void> exportAllAsZip(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final now = DateTime.now();
    final zipFileName =
        'Scripta_Backup_${now.year}_${now.month}_${now.day}.zip';

    try {
      // Mai un backup vuoto/parziale in silenzio (DATA-12): si attende il
      // caricamento e si scaricano le scritture pendenti prima di leggere.
      await _awaitConfirmedState(ref);
      if (!context.mounted) return;
      final allNotes = ref.read(notesProvider).notes;
      final folderState = ref.read(folderProvider);
      final attachmentModels = ref.read(attachmentsProvider).items;
      final folders = flattenFolderTree(folderState.rootFolders);
      final notes = [for (final n in allNotes) _toExportNote(n)];

      if (notes.isEmpty && attachmentModels.isEmpty) {
        final proceed = await _confirmProceed(
          context,
          title: 'Nessuna nota da esportare',
          message:
              'La libreria non contiene note né allegati: il backup '
              'conterrebbe solo cartelle e impostazioni.',
        );
        if (!proceed || !context.mounted) return;
      }

      final problems = _preflightLimitProblems(
        notes: notes,
        folderCount: folders.length,
        attachments: attachmentModels,
      );
      if (problems.isNotEmpty) {
        final proceed = await _confirmProceed(
          context,
          title: 'Backup oltre i limiti di importazione',
          message:
              '${problems.join('\n')}\n\nLo ZIP verrà creato, ma Scripta '
              'potrebbe rifiutarlo in reimportazione.',
        );
        if (!proceed || !context.mounted) return;
      }

      final attachments = await _gatherAttachments(ref);

      // Vedi commento analogo in exportFolderAsZip: codifica su isolate
      // dedicato per non bloccare la UI durante backup voluminosi.
      final result = await compute(buildNotesZipWithAttachments, (
        request: (
          folders: folders,
          notes: notes,
          settings: _settingsSnapshot(ref),
        ),
        attachments: attachments,
      ));

      final saveResult = await _saveExportFile(
        fileName: zipFileName,
        bytes: result.bytes,
        mimeType: 'application/zip',
        dialogTitle: 'Esporta tutte le note come ZIP',
      );

      if (saveResult.saved && context.mounted) {
        await _reportExport(
          context,
          _successMessage(
            'Backup completato (${result.noteCount} note'
            '${result.attachmentCount > 0 ? ' e ${result.attachmentCount} allegati' : ''} '
            'esportati in $zipFileName)',
            saveResult.fallbackPath,
          ),
          _resultWarnings(result),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Errore durante il backup ZIP: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }
}
