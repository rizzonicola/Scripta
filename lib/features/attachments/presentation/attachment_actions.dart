import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/l10n/attachment_strings.dart';
import '../../folders/presentation/folder_picker_dialog.dart';
import '../../folders/providers/folder_provider.dart';
import '../attachment_constants.dart';
import '../models/attachment_model.dart';
import '../providers/attachment_services_provider.dart';
import '../providers/attachments_provider.dart';
import '../services/attachment_store.dart';
import 'attachment_snackbar.dart';

/// Azioni sugli allegati condivise da card, menu contestuale e visualizzatore.
/// Tutte statiche: come `NoteCard`, leggono notifier e stringhe PRIMA degli
/// `await` e non usano più `context`/`ref` dopo.
abstract final class AttachmentActions {
  static Future<void> rename(
    BuildContext context,
    WidgetRef ref,
    AttachmentModel a,
  ) async {
    final strings = AttachmentStrings.of(context);
    final notifier = ref.read(attachmentsProvider.notifier);
    // ATT-16: il campo parte dal nome sanificato (niente controllo/bidi
    // grezzi in UI); salvare senza modifiche ripulisce anche la riga.
    final displayName = attachmentDisplayName(a.name);
    final controller = TextEditingController(text: displayName);
    controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: displayName.length,
    );
    var invalid = false;
    final result = await showDialog<String>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setState) {
          void submit() {
            final value = controller.text.trim();
            if (value.isEmpty || value.runes.length > kAttachmentMaxNameLength) {
              setState(() => invalid = true);
              return;
            }
            Navigator.of(ctx).pop(value);
          }

          return AlertDialog(
            title: Text(strings.renameTitle),
            content: TextField(
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(
                hintText: strings.renameHint,
                errorText: invalid ? strings.renameInvalid : null,
              ),
              onSubmitted: (_) => submit(),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(strings.cancel),
              ),
              FilledButton(onPressed: submit, child: Text(strings.save)),
            ],
          );
        },
      ),
    );
    // Nessun dispose() qui: il dialog è ancora in animazione di chiusura e
    // userebbe il controller; senza listener non trattiene risorse native.
    if (result != null) await notifier.rename(a.id, result);
  }

  static void move(BuildContext context, WidgetRef ref, AttachmentModel a) {
    final strings = AttachmentStrings.of(context);
    final notifier = ref.read(attachmentsProvider.notifier);
    final destinations = flattenFolders(ref.read(folderProvider).rootFolders);
    unawaited(
      showDialog<void>(
        context: context,
        builder: (_) => FolderPickerDialog(
          title: strings.moveToFolder,
          rootIcon: Icons.notes_rounded,
          rootLabel: strings.moveRootLabel,
          emptyLabel: strings.moveNoFolders,
          cancelLabel: strings.cancel,
          destinations: destinations,
          currentFolderId: a.folderId,
          onSelected: (targetId) => notifier.move(a.id, targetId),
        ),
      ),
    );
  }

  static Future<void> confirmDelete(
    BuildContext context,
    WidgetRef ref,
    AttachmentModel a,
  ) async {
    final strings = AttachmentStrings.of(context);
    final notifier = ref.read(attachmentsProvider.notifier);
    final theme = Theme.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(strings.deleteTitle),
        content: Text(strings.deleteMessage(attachmentDisplayName(a.name))),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: Text(strings.cancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: theme.colorScheme.error,
              foregroundColor: theme.colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: Text(strings.delete),
          ),
        ],
      ),
    );
    if (confirmed == true) await notifier.delete(a.id);
  }

  static Future<void> showInfo(BuildContext context, AttachmentModel a) {
    final strings = AttachmentStrings.of(context);
    final locale = Localizations.localeOf(context).toString();
    final fmt = DateFormat.yMMMd(locale).add_Hm();
    final kind = a.kind == AttachmentKind.pdf ? strings.kindPdf : strings.kindImage;
    Widget row(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 96,
            child: Text(
              label,
              style: Theme.of(context).textTheme.labelMedium,
            ),
          ),
          Expanded(child: SelectableText(value)),
        ],
      ),
    );
    return showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(strings.info),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            row(strings.infoName, attachmentDisplayName(a.name)),
            row(strings.infoType, '$kind (${a.mime})'),
            row(strings.infoSize, strings.formatSize(a.sizeBytes)),
            row(strings.infoCreated, fmt.format(a.createdAt)),
            row(strings.infoUpdated, fmt.format(a.updatedAt)),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: Text(strings.close),
          ),
        ],
      ),
    );
  }

  /// "Salva una copia": come l'export delle note, passa i byte al selettore
  /// di sistema (`FilePicker.saveFile`). Per file molto grandi i byte vanno
  /// comunque in memoria: sopra [kAttachmentSaveCopyConfirmBytes] (dimensione
  /// REALE su disco, non quella dichiarata) serve una conferma esplicita
  /// prima di leggerli (ATT-09). Il nome proposto al selettore è sanificato
  /// e con estensione coerente col MIME (ATT-03).
  static Future<void> saveCopy(
    BuildContext context,
    WidgetRef ref,
    AttachmentModel a,
  ) async {
    final strings = AttachmentStrings.of(context);
    final store = ref.read(attachmentStoreProvider);
    final file = await store.fileFor(a.sha256);
    if (!await file.exists()) {
      if (context.mounted) {
        showAttachmentSnackBar(context, strings.fileMissing, isError: true);
      }
      return;
    }
    final int realBytes;
    try {
      realBytes = await file.length();
    } on FileSystemException {
      if (context.mounted) {
        showAttachmentSnackBar(context, strings.fileMissing, isError: true);
      }
      return;
    }
    if (realBytes > kAttachmentSaveCopyConfirmBytes) {
      if (!context.mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          title: Text(strings.saveCopy),
          content: Text(
            '${strings.largeFileWarning} (${strings.formatSize(realBytes)})',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: Text(strings.saveCopy),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    try {
      final bytes = await file.readAsBytes();
      final uri = await FilePicker.saveFile(
        dialogTitle: strings.saveCopy,
        fileName: sanitizeAttachmentFileName(a.name, mime: a.mime),
        bytes: bytes,
        mimeType: a.mime,
      );
      if (uri != null && context.mounted) {
        showAttachmentSnackBar(context, strings.savedCopy);
      }
    } on FileSystemException {
      if (context.mounted) {
        showAttachmentSnackBar(context, strings.saveFailed, isError: true);
      }
    } catch (_) {
      if (context.mounted) {
        showAttachmentSnackBar(context, strings.saveFailed, isError: true);
      }
    }
  }
}
