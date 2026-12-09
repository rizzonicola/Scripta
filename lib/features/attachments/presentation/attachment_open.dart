import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../providers/attachments_provider.dart';
import 'attachment_viewer_page.dart';

/// Apre il visualizzatore dell'allegato [id]. Se il file non è ancora nello
/// store, il download parte subito (azione esplicita: ignora la policy di
/// auto-download); la pagina mostra poi avanzamento o errori.
Future<void> openAttachment(
  BuildContext context,
  WidgetRef ref,
  String id,
) {
  final notifier = ref.read(attachmentsProvider.notifier);
  final available = ref.read(attachmentsByIdProvider)[id];
  final hasFile =
      available != null &&
      ref
          .read(attachmentsProvider)
          .availableShas
          .contains(available.sha256);
  if (!hasFile) unawaited(notifier.requestDownload(id));
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => AttachmentViewerPage(attachmentId: id),
    ),
  );
}
