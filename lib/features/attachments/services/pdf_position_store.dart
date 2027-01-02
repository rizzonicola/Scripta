import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/constants/app_constants.dart';

/// Ultima pagina letta di un PDF, salvata SOLO in locale (SharedPreferences).
/// Non entra nel payload di sync: è una posizione di lettura del dispositivo.
///
/// Nessun metodo lancia eccezioni: se le preferenze non sono leggibili si
/// riparte dalla prima pagina, senza impedire l'apertura del documento.
///
/// La posizione di un allegato rimosso da un ALTRO dispositivo (tombstone
/// remoto o full-resync) viene ripulita da [pruneOrphans] a ogni
/// refresh degli allegati, senza attendere un riavvio.
class PdfPositionStore {
  const PdfPositionStore._();

  static String _key(String attachmentId) =>
      '${AppConstants.prefPdfLastPagePrefix}$attachmentId';

  /// Pagina salvata, oppure 1 se assente o non valida.
  static Future<int> read(String attachmentId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final page = prefs.getInt(_key(attachmentId));
      return page != null && page > 0 ? page : 1;
    } catch (_) {
      return 1;
    }
  }

  /// Best effort: al prossimo avvio si riparte dall'ultima pagina scritta.
  static Future<void> write(String attachmentId, int page) async {
    if (page < 1) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_key(attachmentId), page);
    } catch (_) {
      // Posizione non salvata: nessun impatto sul documento aperto.
    }
  }

  /// Rimuove la posizione di un allegato cancellato.
  static Future<void> remove(String attachmentId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key(attachmentId));
    } catch (_) {
      // Residuo di un intero: non vale bloccare la cancellazione.
    }
  }

  /// Rimuove le posizioni di allegati non più attivi (es. cancellati da un
  /// altro dispositivo). Best effort: un errore lascia solo interi locali
  /// mai letti. Scansiona solo le chiavi col prefisso posizioni, già in
  /// memoria in SharedPreferences.
  static Future<void> pruneOrphans(Set<String> activeIds) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      const prefix = AppConstants.prefPdfLastPagePrefix;
      final orphans = prefs
          .getKeys()
          .where(
            (k) =>
                k.startsWith(prefix) &&
                !activeIds.contains(k.substring(prefix.length)),
          )
          .toList();
      for (final key in orphans) {
        await prefs.remove(key);
      }
    } catch (_) {
      // Best effort: restano solo interi non sincronizzati.
    }
  }

  /// Rimuove tutte le posizioni PDF. Al cambio account gli allegati locali
  /// spariscono: le loro posizioni non devono passare all'account successivo.
  static Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      const prefix = AppConstants.prefPdfLastPagePrefix;
      final keys = prefs.getKeys().where((k) => k.startsWith(prefix)).toList();
      for (final key in keys) {
        await prefs.remove(key);
      }
    } catch (_) {
      // Best effort: restano solo interi non sincronizzati.
    }
  }
}
