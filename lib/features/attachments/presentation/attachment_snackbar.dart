import 'package:material_ui/material_ui.dart';

/// SnackBar del modulo allegati, nello stesso stile di `ImportService`: gli
/// errori hanno l'icona con `colorScheme.error` e NESSUN `backgroundColor`
/// esplicito (niente `Colors.red`); i successi sono un semplice testo.
void showAttachmentSnackBar(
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
