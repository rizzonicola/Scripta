import 'package:material_ui/material_ui.dart';

import 'attachment_viewer_page.dart';

/// Apre il visualizzatore dell'allegato [id]. Il download, se il file non è
/// ancora nello store, parte dalla pagina (azione esplicita: ignora la policy
/// di auto-download).
Future<void> openAttachment(BuildContext context, String id) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => AttachmentViewerPage(attachmentId: id),
    ),
  );
}
