import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/l10n/attachment_strings.dart';
import '../../../core/l10n/desktop_strings.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/color_schemes.dart';
import '../../../core/utils/platform_utils.dart';
import '../../../core/widgets/context_menu.dart';
import '../../notes/models/note_model.dart';
import '../../notes/providers/notes_provider.dart';
import '../models/attachment_model.dart';
import '../providers/attachment_services_provider.dart';
import '../providers/attachments_provider.dart';
import '../services/attachment_transfer_service.dart';
import 'attachment_actions.dart';
import 'attachment_open.dart';

/// Legge solo l'allegato che questa card rappresenta (come `_NoteListItem`):
/// la lista osserva i riferimenti, la card si ricostruisce da sola.
/// Stessa logica di `NoteCard._formatDate` (copiata: quella è privata).
String _formatDate(DateTime dt, String locale) {
  final now = DateTime.now();
  if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
    return DateFormat.Hm(locale).format(dt);
  }
  if (dt.year != now.year) return DateFormat.yMMMd(locale).format(dt);
  return DateFormat.MMMd(locale).format(dt);
}

class AttachmentListItem extends ConsumerWidget {
  const AttachmentListItem({super.key, required this.attachmentId});

  final String attachmentId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final model = ref.watch(
      attachmentsByIdProvider.select((m) => m[attachmentId]),
    );
    if (model == null) return const SizedBox.shrink();
    return AttachmentCard(attachment: model);
  }
}

class AttachmentCard extends ConsumerWidget {
  const AttachmentCard({super.key, required this.attachment});

  final AttachmentModel attachment;

  /// Voci del menu contestuale (tasto destro / pulsante "…").
  static List<ContextMenuEntry> contextMenuEntries(
    BuildContext context,
    WidgetRef ref,
    AttachmentModel a,
  ) {
    final s = AttachmentStrings.of(context);
    final notifier = ref.read(attachmentsProvider.notifier);
    return [
      ContextMenuEntry(
        label: s.open,
        icon: Icons.open_in_new_rounded,
        onSelected: () => openAttachment(context, ref, a.id),
      ),
      ContextMenuEntry(
        label: s.saveCopy,
        icon: Icons.file_download_outlined,
        onSelected: () => AttachmentActions.saveCopy(context, ref, a),
      ),
      ContextMenuEntry(
        label: a.isFavorite ? s.unfavorite : s.favorite,
        icon: a.isFavorite ? Icons.star_outline_rounded : Icons.star_rounded,
        onSelected: () => notifier.toggleFavorite(a.id),
      ),
      ContextMenuEntry(
        label: a.isPinned ? s.unpin : s.pin,
        icon: a.isPinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
        onSelected: () => notifier.togglePin(a.id),
      ),
      ContextMenuEntry(
        label: s.rename,
        icon: Icons.drive_file_rename_outline_rounded,
        onSelected: () => AttachmentActions.rename(context, ref, a),
      ),
      ContextMenuEntry(
        label: s.moveToFolder,
        icon: Icons.drive_file_move_outlined,
        onSelected: () => AttachmentActions.move(context, ref, a),
      ),
      ContextMenuEntry(
        label: s.info,
        icon: Icons.info_outline_rounded,
        onSelected: () => AttachmentActions.showInfo(context, a),
      ),
      if (a.uploadState == AttachmentUploadState.rejected)
        ContextMenuEntry(
          label: s.retryUpload,
          icon: Icons.cloud_upload_outlined,
          onSelected: () => notifier.retryUpload(a.id),
        ),
      const ContextMenuEntry.divider(),
      ContextMenuEntry(
        label: s.delete,
        icon: Icons.delete_outline_rounded,
        isDestructive: true,
        onSelected: () => AttachmentActions.confirmDelete(context, ref, a),
      ),
    ];
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ContextMenuRegion(
      enabled: isDesktopPlatform,
      // Il tasto destro apre il menu dell'allegato, non quello della lista.
      entriesBuilder: (ctx) => contextMenuEntries(ctx, ref, attachment),
      child: _buildCard(context, ref),
    );
  }

  Widget _buildCard(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final s = AttachmentStrings.of(context);
    final a = attachment;
    final isPdf = a.kind == AttachmentKind.pdf;
    final kindLabel = isPdf ? s.kindPdf : s.kindImage;
    final transfer = ref.watch(
      attachmentsProvider.select((st) => st.transfers[a.id]),
    );
    final available = ref.watch(
      attachmentsProvider.select((st) => st.availableShas.contains(a.sha256)),
    );
    final ds = DesktopStrings.of(context);
    final sortOrder = ref.watch(notesProvider.select((st) => st.sortOrder));
    final isCreatedSort =
        sortOrder == NoteSortOrder.createdDesc ||
        sortOrder == NoteSortOrder.createdAsc;
    final dateLabel =
        '${isCreatedSort ? ds.noteCreatedLabel : ds.noteUpdatedLabel} '
        '${_formatDate(isCreatedSort ? a.createdAt : a.updatedAt, Localizations.localeOf(context).toString())}';
    // Miniatura solo se il file è davvero nello store (insieme di sha dal
    // provider: nessun `File.existsSync` nel build).
    final File? thumbFile = (!isPdf && available)
        ? ref.read(attachmentStoreProvider).fileForIfResolved(a.sha256)
        : null;

    return Semantics(
      container: true,
      button: true,
      label: s.semanticsLabel(kindLabel, a.name),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
        child: Material(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(AppTheme.radiusMedium),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => openAttachment(context, ref, a.id),
            borderRadius: BorderRadius.circular(AppTheme.radiusMedium),
            focusColor: theme.colorScheme.primary.withValues(alpha: 0.12),
            hoverColor: theme.colorScheme.primary.withValues(alpha: 0.05),
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 12, 8, 10),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppTheme.radiusMedium),
                border: Border.all(color: theme.colorScheme.outlineVariant),
              ),
              child: Row(
                children: [
                  _LeadingBox(isPdf: isPdf, thumbFile: thumbFile, label: kindLabel),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            if (a.isFavorite) ...[
                              Icon(
                                Icons.star_rounded,
                                size: 15,
                                color: theme.warningColor,
                              ),
                              const SizedBox(width: 4),
                            ],
                            if (a.isPinned) ...[
                              Icon(
                                Icons.push_pin_rounded,
                                size: 14,
                                color: theme.colorScheme.primary,
                              ),
                              const SizedBox(width: 4),
                            ],
                            Expanded(
                              child: Text(
                                a.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              dateLabel,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: theme.mutedTextColor,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                s.subtitle(kindLabel, s.formatSize(a.sizeBytes)),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.mutedTextColor,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              Icons.attach_file_rounded,
                              size: 13,
                              color: theme.mutedTextColor,
                            ),
                          ],
                        ),
                        _StatusLine(
                          attachment: a,
                          transfer: transfer,
                          available: available,
                        ),
                      ],
                    ),
                  ),
                  _AttachmentMenuButton(attachment: a),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Riga di stato sotto il sottotitolo: avanzamento, errore, caricamento in
/// attesa o "non ancora scaricato". Nessun I/O: usa solo stato dei provider.
class _StatusLine extends ConsumerWidget {
  const _StatusLine({
    required this.attachment,
    required this.transfer,
    required this.available,
  });

  final AttachmentModel attachment;
  final TransferProgress? transfer;
  final bool available;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final s = AttachmentStrings.of(context);
    final muted = theme.textTheme.labelSmall?.copyWith(
      color: theme.mutedTextColor,
    );

    Widget line(IconData icon, String text, {bool error = false, Widget? action}) {
      final color = error ? theme.colorScheme.error : theme.mutedTextColor;
      return Padding(
        padding: const EdgeInsets.only(top: 3),
        child: Row(
          children: [
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: muted?.copyWith(color: color),
              ),
            ),
            if (action != null) action,
          ],
        ),
      );
    }

    final t = transfer;
    if (t != null && t.error == null) {
      return Padding(
        padding: const EdgeInsets.only(top: 5, right: 8),
        child: LinearProgressIndicator(value: t.fraction, minHeight: 3),
      );
    }
    if (t != null && t.error != null) {
      final text = switch (t.error!) {
        TransferError.network => s.offline,
        TransferError.missingOnServer => s.missingOnServer,
        TransferError.corrupted => s.corrupted,
        TransferError.rejected => s.uploadRejected,
        TransferError.quota => s.quotaExceeded,
        TransferError.other => s.genericError,
      };
      return line(Icons.error_outline_rounded, text, error: true);
    }
    switch (attachment.uploadState) {
      case AttachmentUploadState.rejected:
        return line(
          Icons.error_outline_rounded,
          s.uploadRejected,
          error: true,
          action: TextButton(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              minimumSize: const Size(0, 24),
            ),
            onPressed: () => ref
                .read(attachmentsProvider.notifier)
                .retryUpload(attachment.id),
            child: Text(s.retryUpload),
          ),
        );
      case AttachmentUploadState.pending:
        return line(Icons.cloud_upload_outlined, s.uploadPending);
      case AttachmentUploadState.synced:
        if (!available) {
          return line(Icons.cloud_download_outlined, s.notDownloaded);
        }
        return const SizedBox.shrink();
    }
  }
}

class _AttachmentMenuButton extends ConsumerWidget {
  const _AttachmentMenuButton({required this.attachment});

  final AttachmentModel attachment;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return Builder(
      builder: (buttonContext) => IconButton(
        icon: Icon(
          Icons.more_horiz_rounded,
          size: 18,
          color: theme.mutedTextColor,
        ),
        tooltip: MaterialLocalizations.of(context).showMenuTooltip,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 44, height: 44),
        onPressed: () {
          final box = buttonContext.findRenderObject() as RenderBox;
          showContextMenu(
            buttonContext,
            box.localToGlobal(Offset(0, box.size.height)),
            AttachmentCard.contextMenuEntries(buttonContext, ref, attachment),
          );
        },
      ),
    );
  }
}

/// Riquadro-icona 44×44: PDF su `tertiaryContainer` (i colori `error*` sono
/// riservati agli errori), immagine con miniatura se il file è presente.
class _LeadingBox extends StatelessWidget {
  const _LeadingBox({
    required this.isPdf,
    required this.thumbFile,
    required this.label,
  });

  final bool isPdf;
  final File? thumbFile;
  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final radius = BorderRadius.circular(AppTheme.radiusSmall);
    if (isPdf) {
      return Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: theme.colorScheme.tertiaryContainer,
          borderRadius: radius,
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.picture_as_pdf_rounded,
              size: 18,
              color: theme.colorScheme.onTertiaryContainer,
            ),
            Text(
              label,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onTertiaryContainer,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      );
    }
    final fallback = Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer,
        borderRadius: radius,
      ),
      child: Icon(
        Icons.image_outlined,
        color: theme.colorScheme.onSecondaryContainer,
      ),
    );
    final file = thumbFile;
    if (file == null) return fallback;
    return ClipRRect(
      borderRadius: radius,
      child: SizedBox(
        width: 44,
        height: 44,
        child: Image.file(
          file,
          cacheWidth: 132,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (context, error, stack) => fallback,
        ),
      ),
    );
  }
}
