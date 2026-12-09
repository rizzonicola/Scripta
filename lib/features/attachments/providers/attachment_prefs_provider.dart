// StateNotifier è "legacy" in Riverpod 3 (stesso import di notes_provider.dart).
import 'package:flutter_riverpod/legacy.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/constants/app_constants.dart';
import '../models/attachment_auto_download.dart';

export '../models/attachment_auto_download.dart';

/// Preferenza di auto-download degli allegati. Salvata SOLO in locale
/// (SharedPreferences): non entra in `AppSettings` né nelle impostazioni
/// sincronizzate col server, perché dipende dal dispositivo (spazio, rete).
class AttachmentPrefsNotifier extends StateNotifier<AttachmentAutoDownload> {
  AttachmentPrefsNotifier() : super(AttachmentAutoDownload.small) {
    load();
  }

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(AppConstants.prefAttachmentAutoDownload);
      final value = AttachmentAutoDownload.values.firstWhere(
        (v) => v.name == raw,
        orElse: () => AttachmentAutoDownload.small,
      );
      if (mounted) state = value;
    } catch (_) {
      // Preferenza illeggibile: resta il predefinito.
    }
  }

  Future<void> set(AttachmentAutoDownload value) async {
    state = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppConstants.prefAttachmentAutoDownload, value.name);
    } catch (_) {
      // Best effort: il valore resta valido per la sessione.
    }
  }
}

final attachmentPrefsProvider =
    StateNotifierProvider<AttachmentPrefsNotifier, AttachmentAutoDownload>(
      (ref) => AttachmentPrefsNotifier(),
    );
