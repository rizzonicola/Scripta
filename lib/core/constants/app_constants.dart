class AppConstants {
  static const String appName = 'Scripta';
  static const String appVersion = '1.4.0';
  static const String githubUrl = 'https://github.com/rizzonicola/Scripta';

  // NESSUN server di default: l'app non deve mai inviare credenziali o dati
  // a un server di terzi senza che l'utente ne abbia indicato uno. Il campo
  // "Server" parte vuoto; questo è solo il segnaposto (dominio riservato
  // example.com, RFC 2606) mostrato come suggerimento di formato.
  static const String serverUrlPlaceholder = 'https://notes.example.com';

  // Tipografia: stessi limiti usati da Slider e dropdown in Impostazioni,
  // così la normalizzazione dei valori remoti non può divergere dalla UI.
  static const List<String> supportedFontFamilies = ['Inter', 'JetBrains Mono'];
  static const double minFontSize = 13.0;
  static const double maxFontSize = 24.0;
  static const double minLineHeight = 1.2;
  static const double maxLineHeight = 2.2;

  // Breakpoints
  static const double mobileBreakpoint = 600.0;
  static const double tabletBreakpoint = 1024.0;

  // Sidebar widths
  static const double folderSidebarWidth = 240.0;
  static const double notesListWidth = 320.0;

  // Preferences keys
  static const String prefLocale = 'scripta_locale';
  static const String prefThemeMode = 'scripta_theme_mode';
  static const String prefThemeId = 'scripta_theme_id';
  static const String prefFontFamily = 'scripta_font_family';
  static const String prefApplyFontGlobally = 'scripta_apply_font_globally';
  static const String prefFontSize = 'scripta_font_size';
  static const String prefLineHeight = 'scripta_line_height';
  static const String prefSortMode = 'scripta_sort_mode';
  // Ordinamento PER VISTA ("Tutte le note" e ogni cartella): mappa JSON
  // scope -> nome del NoteSortOrder, e (solo per le cartelle) mappa JSON
  // scope -> elenco ordinato di id per l'ordine manuale. `prefSortMode` resta
  // solo come valore iniziale di ripiego (compatibilità con versioni precedenti).
  static const String prefSortModeByScope = 'scripta_sort_mode_by_scope';
  static const String prefCustomOrderByScope = 'scripta_custom_order_by_scope';
  static const String prefOnboardingCompleted = 'scripta_onboarding_completed';
  static const String prefHapticIntensity = 'scripta_haptic_intensity';
  // Auto-download degli allegati: preferenza SOLO locale (non sincronizzata).
  static const String prefAttachmentAutoDownload =
      'scripta_attachment_auto_download';
  // Ultima pagina letta di un PDF, per id allegato. SOLO locale: non fa parte
  // del payload di sync.
  static const String prefPdfLastPagePrefix = 'scripta_pdf_last_page_';

  /// Valore sincronizzato per la lingua “Sistema” (locale locale `null`).
  static const String remoteLanguageSystem = 'system';

  // Preferenze della sincronizzazione.
  static const String prefSyncOnLaunch = 'scripta_sync_on_launch';
  static const String prefSyncOnLifecycle = 'scripta_sync_on_lifecycle';
  static const String prefSyncOnNoteSwitch = 'scripta_sync_on_note_switch';
  static const String prefSyncOnInactivity = 'scripta_sync_on_inactivity';
  static const String prefSyncInactivitySeconds =
      'scripta_sync_inactivity_seconds';
  static const String prefLastSyncTime = 'scripta_last_sync_timestamp';
  static const String prefLastOnline = 'scripta_last_online';
  static const String prefTokenExpiresAt = 'scripta_token_expires_at_ms';
  static const String prefSyncOrdering = 'scripta_sync_ordering';

  /// Restrizione http in chiaro alla rete locale (default attiva):
  /// spenta, http è ammesso anche fuori dall'allowlist locale,
  /// pubblico incluso. Preferenza del dispositivo, non della
  /// sessione: sopravvive a disconnect e vale per entrambi i
  /// trasporti. Chiave nuova di proposito: la vecchia
  /// `scripta_block_http_server_names` (consenso al solo http verso
  /// nomi che risolvono privati) NON viene letta, così quel consenso
  /// più stretto non eredita il pubblico.
  static const String prefRestrictHttpToLocalNetwork =
      'scripta_restrict_http_to_local_network';
  // Ultimo blob di posizionamento confermato dal server (JSON canonico) e
  // versione su cui costruire il prossimo push. Servono a riconoscere le
  // modifiche locali e a evitare di sovrascrivere un reset fatto altrove.
  static const String prefOrderingSnapshot = 'scripta_ordering_snapshot';
  static const String prefOrderingVersion = 'scripta_ordering_version';
  static const String prefQuotaExceeded = 'scripta_quota_exceeded';

  /// Prefisso delle chiavi usate dal fallback iOS/macOS di SecureStorageService.
  static const String prefSecureFallbackPrefix = 'scripta_secure_fallback_';

  // Ripresa della sessione: l'ultima posizione dell'utente (modalità
  // Modifica/Visualizza, cartella, nota aperta, pannello editor su mobile).
  // Puramente locali: non fanno parte del payload di sync. Vedi
  // core/services/session_state_service.dart.
  static const String prefSessionEditorMode = 'scripta_session_editor_mode';
  static const String prefSessionFolderId = 'scripta_session_folder_id';
  static const String prefSessionNoteId = 'scripta_session_note_id';
  static const String prefSessionMobileEditorOpen =
      'scripta_session_mobile_editor_open';
}
