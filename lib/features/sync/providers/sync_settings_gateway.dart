import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/sync_models.dart';

/// Operazioni del motore di sync che servono a `SettingsNotifier` per inviare
/// al server le preferenze di aspetto.
///
/// PERCHÉ esiste: le impostazioni chiamano `syncProvider` per la PUT, mentre
/// `SyncNotifier` deve poter leggere/applicare le stesse impostazioni durante
/// la sync. Importarsi a vicenda creava un ciclo fra i due provider. Il verso
/// "sync → impostazioni" resta diretto (il motore deve poter applicare la
/// fotografia remota); solo il verso "impostazioni → sync" passa da questa
/// interfaccia neutra:
///
///     sync_provider → settings_provider
///     settings_provider → sync_settings_gateway
///
/// `SyncNotifier` si registra alla costruzione. Se il gateway non è ancora
/// disponibile (nessuna sessione di sync creata) l'invio resta in coda finché
/// non arriva un flush successivo: non viene mai perso silenziosamente.
/// Esito di un tentativo di invio delle impostazioni di aspetto.
/// Distinguere gli esiti evita retry infiniti: un trasporto che non
/// supporta le impostazioni (WebDAV) o un gate che blocca senza
/// rete (permesso LAN negato) non devono alimentare un timer.
enum SyncSettingsPushOutcome {
  /// Il server ha accettato il payload: niente da conservare.
  sent,

  /// Fallimento transitorio (rete/5xx) con sessione attiva: il
  /// chiamante conserva il payload e ritenta con timer.
  retryLater,

  /// Nessuna richiesta partita e nessun timer: payload conservato,
  /// si riprova al prossimo trigger naturale (sync manuale, resume,
  /// nuova modifica). Es. permesso di rete locale negato, o nessuna
  /// sessione attiva al momento.
  deferred,

  /// Le impostazioni di aspetto non sono supportate dal trasporto
  /// attivo (WebDAV), o la sessione a cui apparteneva il payload è
  /// cambiata durante l'invio: payload scartato, nessun retry.
  unsupported,
}

abstract interface class SyncSettingsGateway {
  bool get isAuthenticated;

  /// Invia il payload e dichiara l'esito tipizzato (vedi
  /// [SyncSettingsPushOutcome]): il chiamante decide conservazione,
  /// timer o scarto senza inferirlo da un bool.
  Future<SyncSettingsPushOutcome> pushUserSettings(UserSettingsDto settings);
}

/// Registro mutabile del gateway. Vive in un file neutro (importa solo modelli
/// e Riverpod) così nessuno dei due provider deve importare l'altro.
class SyncSettingsGatewayRegistry {
  SyncSettingsGateway? gateway;

  void register(SyncSettingsGateway value) {
    gateway = value;
  }

  void unregister(SyncSettingsGateway value) {
    if (identical(gateway, value)) gateway = null;
  }
}

final syncSettingsGatewayProvider = Provider<SyncSettingsGatewayRegistry>(
  (ref) => SyncSettingsGatewayRegistry(),
);
