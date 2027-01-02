// ignore_for_file: deprecated_member_use

// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Italian (`it`).
class AppLocalizationsIt extends AppLocalizations {
  AppLocalizationsIt([String locale = 'it']) : super(locale);

  @override
  String get appName => 'Scripta';

  @override
  String get allNotes => 'Tutte le Note';

  @override
  String get folders => 'Cartelle';

  @override
  String get newFolder => 'Nuova Cartella';

  @override
  String get newSubfolder => 'Nuova Sottocartella';

  @override
  String get folderName => 'Nome Cartella';

  @override
  String get renameFolder => 'Rinomina Cartella';

  @override
  String get deleteFolder => 'Elimina Cartella';

  @override
  String deleteFolderConfirmationWithCounts(
    String name,
    int notes,
    int attachments,
  ) {
    return 'Eliminare «$name»? Verranno eliminati anche $notes note e $attachments allegati in questa cartella e nelle sottocartelle, su questo e sugli altri dispositivi collegati. L\'azione è irreversibile.';
  }

  @override
  String get cancel => 'Annulla';

  @override
  String get confirm => 'Conferma';

  @override
  String get save => 'Salva';

  @override
  String get saveErrorTitle => 'Salvataggio non riuscito';

  @override
  String get saveErrorBody =>
      'Le modifiche restano in memoria. Nuovo tentativo automatico in corso.';

  @override
  String get retry => 'Riprova';

  @override
  String get searchNotes => 'Cerca note...';

  @override
  String get newNote => 'Nuova Nota';

  @override
  String get noNotes => 'Nessuna nota presente';

  @override
  String get noNotesFound => 'Nessuna nota corrisponde alla ricerca';

  @override
  String get createFirstNote => 'Crea la tua prima nota per iniziare';

  @override
  String get untitledNote => 'Nota Senza Titolo';

  @override
  String get writeMarkdownHere => 'Inizia a scrivere in markdown qui...';

  @override
  String get readOnly => 'Sola Lettura';

  @override
  String get edit => 'Modifica';

  @override
  String get focusMode => 'Modalità Focus';

  @override
  String get exitFocusMode => 'Esci da Focus Mode';

  @override
  String get undo => 'Annulla';

  @override
  String get redo => 'Ripristina';

  @override
  String get bold => 'Grassetto';

  @override
  String get italic => 'Corsivo';

  @override
  String get heading1 => 'Titolo 1';

  @override
  String get heading2 => 'Titolo 2';

  @override
  String get heading3 => 'Titolo 3';

  @override
  String get bulletList => 'Elenco Puntato';

  @override
  String get numberedList => 'Elenco Numerato';

  @override
  String get table => 'Tabella';

  @override
  String get link => 'Collegamento';

  @override
  String get codeBlock => 'Blocco di Codice';

  @override
  String get codeCopied => 'Copiato!';

  @override
  String get taskList => 'Lista di Controllo';

  @override
  String get settings => 'Impostazioni';

  @override
  String get theme => 'Tema';

  @override
  String get themeSystem => 'Predefinito di Sistema';

  @override
  String get themeLight => 'Chiaro';

  @override
  String get themeDark => 'Scuro';

  @override
  String get themePalette => 'Palette Colori';

  @override
  String get sortBy => 'Ordina per';

  @override
  String get sortUpdatedDesc => 'Ultima modifica (Più recenti)';

  @override
  String get sortUpdatedAsc => 'Ultima modifica (Meno recenti)';

  @override
  String get sortCreatedDesc => 'Data creazione (Più recenti)';

  @override
  String get sortCreatedAsc => 'Data creazione (Meno recenti)';

  @override
  String get sortTitleAsc => 'Titolo (A - Z)';

  @override
  String get sortTitleDesc => 'Titolo (Z - A)';

  @override
  String get sortCustom => 'Personalizzato (Trascina e rilascia)';

  @override
  String get language => 'Lingua';

  @override
  String get languageSystem => 'Predefinita di Sistema';

  @override
  String get languageEn => 'English';

  @override
  String get languageIt => 'Italiano';

  @override
  String get languageFr => 'Français';

  @override
  String get typography => 'Tipografia';

  @override
  String get fontFamily => 'Famiglia di Font';

  @override
  String get applyFontToInterface => 'Applica a tutta l’interfaccia';

  @override
  String get applyFontToInterfaceDescription =>
      'Se disattivato, solo l’editor usa il font scelto; l’interfaccia resta in Inter.';

  @override
  String get fontSize => 'Dimensione Testo';

  @override
  String get lineHeight => 'Interlinea';

  @override
  String get hapticFeedback => 'Feedback Tattile';

  @override
  String get about => 'Info & Crediti';

  @override
  String get aboutDescription =>
      'Scripta è uno strumento minimalista per la scrittura di note in Markdown, pensato per eleganza e concentrazione.';

  @override
  String get openSourceLicenses => 'Licenze Open Source';

  @override
  String get version => 'Versione';

  @override
  String get onboardingWelcomeTitle => 'Benvenuto in Scripta';

  @override
  String get onboardingWelcomeDesc =>
      'Uno spazio di scrittura moderno e privo di distrazioni, creato esclusivamente per il puro Markdown.';

  @override
  String get onboardingDualTitle => 'Potenza Dual Mode';

  @override
  String get onboardingDualDesc =>
      'Passa senza interruzioni tra la scrittura libera e la resa impeccabile in Sola Lettura con selezione testo nativa e copia rapida del codice.';

  @override
  String get onboardingFocusTitle => 'Focus Immersivo';

  @override
  String get onboardingFocusDesc =>
      'Un tocco e scompaiono barre laterali e pulsanti, lasciando spazio solo ai tuoi pensieri a schermo intero.';

  @override
  String get onboardingFoldersTitle => 'Organizzazione ad Albero';

  @override
  String get onboardingFoldersDesc =>
      'Struttura la tua conoscenza con cartelle e sottocartelle illimitate, ordinamento personalizzato e ricerca istantanea.';

  @override
  String get getStarted => 'Inizia Ora';

  @override
  String get next => 'Avanti';

  @override
  String get skip => 'Salta';

  @override
  String get delete => 'Elimina';

  @override
  String get deleteNoteConfirmationTitle => 'Elimina nota';

  @override
  String get deleteNoteConfirmation =>
      'Sei sicuro di voler eliminare questa nota? L\'azione è irreversibile.';

  @override
  String get accountServerSection => 'SINCRONIZZAZIONE';

  @override
  String get syncTogglesSection => 'TRIGGER DI SINCRONIZZAZIONE';

  @override
  String get syncSecuritySection => 'SICUREZZA';

  @override
  String get manualSync => 'Sincronizzazione Manuale';

  @override
  String get manualSyncDesc =>
      'Avvia subito un ciclo di sincronizzazione bidirezionale';

  @override
  String get syncNow => 'Sincronizza Ora';

  @override
  String get syncOnAppLaunch => 'All\'avvio dell\'app';

  @override
  String get syncOnAppLaunchDesc =>
      'Scarica le note più recenti e le preferenze quando apri l\'app';

  @override
  String get syncOnAppLifecycle => 'Alla chiusura / background';

  @override
  String get syncOnAppLifecycleDesc =>
      'Sincronizza le modifiche quando l\'app va in pausa, in background o viene chiusa';

  @override
  String get syncOnNoteSwitch => 'Alla chiusura editor / cambio nota';

  @override
  String get syncOnNoteSwitchDesc =>
      'Sincronizza non appena passi a una nuova nota o chiudi l\'editor';

  @override
  String get syncOnInactivity => 'Automatico su inattività (Debounce)';

  @override
  String get syncOnInactivityDesc =>
      'Sincronizza automaticamente dopo un intervallo di inattività durante la digitazione';

  @override
  String get inactivityInterval => 'Intervallo di inattività';

  @override
  String get seconds => 'secondi';

  @override
  String get inactivityMinDefault => 'Minimo: 10s • Predefinito: 30s';

  @override
  String get syncOrdering => 'Sincronizza ordinamento';

  @override
  String get syncOrderingDesc =>
      'Mantieni allineati tra i dispositivi l\'ordine delle cartelle, l\'ordine manuale delle note e i criteri di ordinamento';

  @override
  String get deleteOrderingData => 'Elimina dati di posizionamento';

  @override
  String get deleteOrderingDataConfirmTitle =>
      'Eliminare i dati di posizionamento?';

  @override
  String get deleteOrderingDataConfirmMessage =>
      'L\'ordine di cartelle e note e i criteri di ordinamento verranno azzerati su tutti i dispositivi collegati a questo account.';

  @override
  String get deleteOrderingDataAction => 'Elimina dati';

  @override
  String get orderingDataDeleted => 'Dati di posizionamento eliminati';

  @override
  String get orderingResetFailed =>
      'Impossibile eliminare i dati di posizionamento';

  @override
  String get orderingResetSyncOrderingOff =>
      'Riattiva la sincronizzazione dell\'ordinamento per eliminare i dati di posizionamento';

  @override
  String get quotaExceededTitle => 'Sincronizzazione sospesa';

  @override
  String get quotaExceededMessage =>
      'Lo spazio di archiviazione dell\'account è esaurito. Le modifiche restano su questo dispositivo e verranno sincronizzate quando liberi spazio o l\'amministratore aumenta la quota.';

  @override
  String get quotaExceededSnack =>
      'Sincronizzazione sospesa: quota di archiviazione dell\'account raggiunta.';

  @override
  String get storageUsageLabel => 'Spazio usato';

  @override
  String get serverUrlLabel => 'URL Server Backend';

  @override
  String get usernameLabel => 'Username';

  @override
  String get passwordLabel => 'Password';

  @override
  String get connectLogin => 'Login / Connetti al Server';

  @override
  String get lanHttpWarningTitle =>
      'Connessione non cifrata sulla rete locale o VPN';

  @override
  String get lanHttpWarningMessage =>
      'Questo server viene raggiunto in http:// sulla rete locale o VPN: password, token di accesso, note e allegati viaggiano non cifrati e possono essere letti o modificati da chiunque sulla stessa rete. Continua solo su una rete di cui ti fidi.';

  @override
  String get lanHttpConfirmAction => 'Connetti comunque';

  @override
  String get publicHttpWarningTitle =>
      'HTTP non cifrato: potrebbe essere internet pubblico';

  @override
  String get publicHttpWarningMessage =>
      'Questo indirizzo è un nome di server o un indirizzo pubblico raggiunto in http://, fuori dall\'elenco della rete locale: potrebbe trovarsi su internet pubblico. Password, token di accesso, note e allegati viaggiano in chiaro e possono essere letti, copiati o modificati da chiunque sul percorso, senza alcuna garanzia sull\'identità del server. Usa https:// quando possibile.';

  @override
  String get blockUnencryptedHttpTitle =>
      'Blocca HTTP non cifrato verso nomi di server e indirizzi pubblici';

  @override
  String get blockUnencryptedHttpOnDesc =>
      'Attiva: http:// verso nomi di server e indirizzi pubblici è bloccato per ogni indirizzo, presente e futuro, sia per il server Scripta sia per WebDAV, finché non la disattivi. Restano ammessi solo https://, loopback e indirizzi numerici privati locali o VPN (e nomi locali come nas.local, nas.home.arpa e nas.ts.net); http:// locale non cifrato mostra comunque avvisi.';

  @override
  String get blockUnencryptedHttpOffDesc =>
      'Disattiva: http:// è ammesso anche verso nomi di server e indirizzi pubblici su internet, per ogni indirizzo, presente e futuro, sia per il server Scripta sia per WebDAV, finché non la riattivi. Credenziali, note e allegati possono viaggiare in chiaro. Riattivala se non accetti pienamente questo rischio.';

  @override
  String get blockUnencryptedHttpOffWarningTitle =>
      'Protezione disattivata: HTTP non cifrato verso internet pubblico ammesso';

  @override
  String get blockUnencryptedHttpOffWarningMessage =>
      'http:// verso nomi di server e indirizzi pubblici è ammesso per il server Scripta e per WebDAV. Password, password app, token di accesso, note e allegati possono viaggiare in chiaro su internet ed essere letti, copiati o modificati da chiunque sul percorso, senza alcuna garanzia sull\'identità del server. Resta disattivata finché non la riattivi.';

  @override
  String get blockUnencryptedHttpDisableTitle =>
      'Consentire HTTP non cifrato verso nomi di server e indirizzi pubblici?';

  @override
  String get blockUnencryptedHttpDisableClearTextTitle =>
      'Credenziali, note e allegati in chiaro su internet';

  @override
  String get blockUnencryptedHttpDisableClearTextMessage =>
      'Password, password app e token di accesso, insieme a note e allegati, viaggiano non cifrati. Chiunque sul percorso può leggerli, copiarli e modificarli.';

  @override
  String get blockUnencryptedHttpDisableImpersonationTitle =>
      'Nessuna garanzia sull\'identità del server';

  @override
  String get blockUnencryptedHttpDisableImpersonationMessage =>
      'Un server falso o un reindirizzamento DNS può impersonare il tuo server, raccogliere le credenziali e fornire a Scripta dati alterati.';

  @override
  String get blockUnencryptedHttpDisableScopeTitle =>
      'Entrambi i trasporti, ogni indirizzo, finché non riattivi';

  @override
  String get blockUnencryptedHttpDisableScopeMessage =>
      'Server Scripta e WebDAV: ogni connessione http://, presente e futura. Disattivando di nuovo verrà chiesta di nuovo questa conferma.';

  @override
  String get blockUnencryptedHttpDisableRedirectTitle =>
      'Un reindirizzamento a https:// non ti protegge';

  @override
  String get blockUnencryptedHttpDisableRedirectMessage =>
      'La prima richiesta http:// è già stata inviata in chiaro, credenziali incluse.';

  @override
  String get blockUnencryptedHttpDisableAction =>
      'Disattiva e permetti HTTP pubblico';

  @override
  String get blockUnencryptedHttpDisableDetailTitle => 'Da sapere inoltre';

  @override
  String blockUnencryptedHttpDisableActionWait(int seconds) {
    return 'Disattiva e permetti HTTP pubblico ($seconds s)';
  }

  @override
  String get blockUnencryptedHttpDisableWaitSemantics =>
      'Disattiva e permetti HTTP pubblico. Attendi 5 secondi: leggi gli avvisi, poi conferma.';

  @override
  String get blockUnencryptedHttpDisableReadySemantics =>
      'Attesa terminata: Disattiva e permetti HTTP pubblico è ora disponibile.';

  @override
  String get blockUnencryptedHttpDisablePersistFailed =>
      'Impossibile salvare la modifica: la protezione resta attiva. Riprova.';

  @override
  String get blockUnencryptedHttpEnablePersistFailed =>
      'La protezione è attiva per ora, ma la modifica non è stata salvata e potrebbe annullarsi al riavvio dell\'app. Disattivala e riattivala per riprovare.';

  @override
  String get httpBlockedBySettingHintTitle =>
      'Bloccato: http:// verso un nome di server o un indirizzo pubblico';

  @override
  String get httpBlockedBySettingHintMessage =>
      'L\'impostazione «Blocca HTTP non cifrato verso nomi di server e indirizzi pubblici» è attiva, quindi questo indirizzo verrà rifiutato. Usa https:// o un indirizzo privato locale numerico, oppure disattiva quell\'impostazione nella sezione Sicurezza qui sotto, solo se accetti che credenziali, note e allegati viaggino in chiaro su internet.';

  @override
  String get httpAmbiguousFormTitle =>
      'Questa forma di indirizzo è sempre rifiutata';

  @override
  String get httpAmbiguousFormMessage =>
      'Questo indirizzo http:// usa una forma host numerica ambigua o invalida (ad esempio 3232235521 o 192.168.001.1) che sistemi diversi possono leggere come indirizzi diversi. Scripta la rifiuta sempre, anche con l\'impostazione di sicurezza disattivata. Usa https://, un nome di server o un indirizzo numerico canonico come 192.168.1.1.';

  @override
  String get connectedHttpBlockedTitle =>
      'Connessione bloccata dall\'impostazione «Blocca HTTP non cifrato verso nomi di server e indirizzi pubblici»';

  @override
  String get connectedHttpBlockedMessage =>
      'Questa connessione usa http:// verso un nome di server o un indirizzo pubblico, quindi la sincronizzazione è fermata finché quell\'impostazione è attiva. Usa https://, oppure disattiva l\'impostazione nella sezione Sicurezza qui sotto solo se accetti che credenziali, note e allegati viaggino in chiaro su internet.';

  @override
  String get syncErrorHttpBlockedBySetting =>
      'Connessione bloccata: http:// verso un nome di server o un indirizzo pubblico è vietato dall\'impostazione «Blocca HTTP non cifrato verso nomi di server e indirizzi pubblici». Usa https:// o un indirizzo privato locale numerico, oppure disattiva quell\'impostazione nelle impostazioni di sincronizzazione.';

  @override
  String get webdav_connect_error_httpBlockedBySetting =>
      'Connessione bloccata: http:// verso un nome di server o un indirizzo pubblico è vietato dall\'impostazione «Blocca HTTP non cifrato verso nomi di server e indirizzi pubblici». Usa https:// o un indirizzo privato locale numerico, oppure disattiva quell\'impostazione nelle impostazioni di sincronizzazione.';

  @override
  String get disconnect => 'Disconnetti';

  @override
  String get notConnected => 'Non connesso';

  @override
  String get transportBackend => 'Server Scripta';

  @override
  String get transportWebDav => 'WebDAV';

  @override
  String get transportBackendDesc => 'Il tuo server Scripta dedicato';

  @override
  String get transportWebDavDesc => 'Nextcloud o un altro cloud tuo (WebDAV)';

  @override
  String get transportBackendChip => 'SERVER SCRIPTA';

  @override
  String get transportWebDavChip => 'WEBDAV';

  @override
  String get cloudAddressLabel => 'Indirizzo del tuo cloud';

  @override
  String get cloudAddressHelper =>
      'Incolla l\'indirizzo del tuo Nextcloud: pensiamo noi al resto.';

  @override
  String get appPasswordLabel => 'Password app';

  @override
  String get appPasswordHelpTitle => 'Come creare una password app';

  @override
  String get appPasswordHelpSteps =>
      'Su Nextcloud: Impostazioni → Personale → Sicurezza → Dispositivi e sessioni, poi crea una nuova password app e incollala qui.\n• Con l\'autenticazione a due fattori la password principale viene rifiutata: serve una password app.\n• Se la password app è mostrata a gruppi separati da spazi, incollala così com\'è: gli spazi vengono rimossi automaticamente.\n• Su altri cloud WebDAV, crea una password app dedicata o un sotto-account se disponibili.';

  @override
  String get webdavAdvancedOptions => 'Opzioni avanzate';

  @override
  String get webdavFolderLabel => 'Nome cartella';

  @override
  String get webdavFolderHelper =>
      'Cartella dedicata alle note Scripta nel tuo cloud.';

  @override
  String get webdavConnectAction => 'Collega e sincronizza';

  @override
  String get webdavCheckingPhase => 'Connessione e verifica della cartella…';

  @override
  String get webdavSyncingPhase => 'Sincronizzazione…';

  @override
  String get webdavPlainNotesNotice =>
      'Le note sono in chiaro nella tua cartella cloud';

  @override
  String get webdavDisconnectTitle => 'Disconnettere WebDAV?';

  @override
  String get webdavDisconnectMessage =>
      'Le note restano intatte su questo dispositivo e nella tua cartella cloud. Scripta dimentica solo le credenziali di questa connessione.';

  @override
  String get webdavDisconnectFailed =>
      'Disconnessione non riuscita: le credenziali WebDAV non sono state rimosse. Riprova.';

  @override
  String get webdavLanHttpWarningTitle =>
      'Connessione non cifrata sulla rete locale o VPN';

  @override
  String get webdavLanHttpWarningMessage =>
      'Questo cloud viene raggiunto in http:// sulla rete locale o VPN: password app, note e allegati viaggiano non cifrati e possono essere letti o modificati da chiunque sulla stessa rete. Continua solo su una rete fidata e usa una password app dedicata, revocabile in qualsiasi momento.';

  @override
  String get webdavPublicHttpWarningTitle =>
      'HTTP non cifrato: potrebbe essere internet pubblico';

  @override
  String get webdavPublicHttpWarningMessage =>
      'Questo indirizzo è un nome di server o un indirizzo pubblico raggiunto in http://, fuori dall\'elenco della rete locale: potrebbe trovarsi su internet pubblico. Password app, note e allegati viaggiano in chiaro e possono essere letti, copiati o modificati da chiunque sul percorso, senza alcuna garanzia sull\'identità del server. Usa https:// quando possibile e una password app dedicata, revocabile in qualsiasi momento.';

  @override
  String get webdavCredentialConfirmTitle =>
      'Inviare le credenziali a questo host?';

  @override
  String webdavCredentialConfirmMessage(String host, String folder) {
    return 'Username e password app verranno inviati solo a $host, per la cartella «$folder». Usa una password app dedicata a Scripta, così puoi revocarla in qualsiasi momento senza cambiare la password principale.';
  }

  @override
  String get webdavSendCredentialsAction => 'Invia e verifica';

  @override
  String get webdavPreviewTitle => 'Anteprima prima sincronizzazione';

  @override
  String webdavPreviewCounts(int local, int remote) {
    return 'Note su questo dispositivo: $local.\nNote già nella cartella cloud: $remote.\nVerranno unite: niente viene sovrascritto in silenzio.';
  }

  @override
  String webdavPreviewRemoteTotals(
    int notes,
    String noteBytes,
    int attachments,
    String attachmentBytes,
  ) {
    return 'Libreria remota: $notes note ($noteBytes), $attachments allegati ($attachmentBytes).';
  }

  @override
  String webdavPreviewRemoteEmpty(int local) {
    return 'La cartella cloud è vuota.\nNote da caricare da questo dispositivo: $local.';
  }

  @override
  String get webdavPreviewUnknownFiles =>
      'La cartella contiene anche file che non sono note Scripta. È consigliata una cartella dedicata; quei file non verranno toccati.';

  @override
  String get webdavPreviewVaultMismatch =>
      'Questa cartella appartiene a una libreria Scripta diversa. Il collegamento potrebbe richiedere la sostituzione della libreria locale: ti verrà chiesta conferma prima di qualsiasi eliminazione.';

  @override
  String get webdavPreviewAccountSwitch =>
      'È un account o un cloud diverso da quello usato in precedenza su questo dispositivo. Ti verrà chiesta conferma prima di eliminare qualsiasi dato locale.';

  @override
  String get webdavPreviewMemoryOnly =>
      'Le credenziali non possono essere salvate in modo sicuro su questo dispositivo: resteranno solo in memoria e dovrai reinserirle dopo il riavvio dell\'app.';

  @override
  String get webdavConnectedSuccess =>
      'WebDAV collegato: sincronizzazione completata.';

  @override
  String get requiredField => 'Campo obbligatorio';

  @override
  String get webdavAddressInvalid =>
      'Inserisci un indirizzo cloud valido che inizi con https:// o http://.';

  @override
  String get webdavAddressComponentsInvalid =>
      'Rimuovi credenziali, parametri di query e frammenti dall’indirizzo cloud.';

  @override
  String get webdavAddressInsecure =>
      'Indirizzo cloud non sicuro: per questo indirizzo usa https://. http:// verso nomi di server e indirizzi pubblici è vietato finché l\'impostazione «Blocca HTTP non cifrato verso nomi di server e indirizzi pubblici» è attiva, e le forme di indirizzo ambigue sono rifiutate anche quando è disattiva.';

  @override
  String get webdavUsernameInvalid =>
      'Inserisci uno username valido, senza barre o caratteri di controllo.';

  @override
  String get webdavFolderInvalid =>
      'Inserisci un singolo nome di cartella, senza barre o punto finale.';

  @override
  String webdavPreviewFolderWillBeCreated(String folder) {
    return 'Cartella da creare nel tuo cloud: «$folder».';
  }

  @override
  String get webdavPreviewManifestRecovered =>
      'Il manifest Scripta principale non è leggibile, quindi verrà usata la copia precedente valida.';

  @override
  String webdavPreviewQuota(String used, String available) {
    return 'Spazio cloud dichiarato dal server — usato: $used; disponibile: $available.';
  }

  @override
  String webdavPreviewQuotaUsed(String used) {
    return 'Spazio cloud dichiarato dal server — usato: $used.';
  }

  @override
  String webdavPreviewQuotaAvailable(String available) {
    return 'Spazio cloud dichiarato dal server — disponibile: $available.';
  }

  @override
  String get webdavConnectStillWorking =>
      'Operazione ancora in corso… Con una connessione lenta può richiedere tempo. Tieni Scripta aperta; durante questa verifica non è possibile annullare.';

  @override
  String get backendDisconnectTitle => 'Disconnettere il server Scripta?';

  @override
  String get backendDisconnectMessage =>
      'Le note restano su questo dispositivo. Scripta chiuderà questa sessione e dimenticherà le sue credenziali; per ricollegarti dovrai accedere di nuovo.';

  @override
  String get webdavQuotaExceededMessage =>
      'Lo spazio di archiviazione dichiarato dal tuo cloud è esaurito. Le modifiche restano su questo dispositivo e verranno sincronizzate quando lo spazio sarà di nuovo disponibile.';

  @override
  String get webdavMemoryOnlyNotice =>
      'Le credenziali restano solo in memoria su questo dispositivo: dovrai reinserirle dopo il riavvio dell’app.';

  @override
  String get syncCancelledLocalDataKept =>
      'Collegamento annullato: dati locali conservati.';

  @override
  String get syncCompletedWithPending =>
      'Sincronizzazione completata, con alcuni elementi ancora in attesa.';

  @override
  String get syncFullResyncKept =>
      'Sincronizzazione sospesa: dati locali conservati. Il server dichiara un archivio molto più piccolo di quello locale.';

  @override
  String get syncRejectedGeneric =>
      'Sincronizzazione non riuscita: alcuni elementi non sono validi per il server.';

  @override
  String get syncLocalError =>
      'Sincronizzazione non riuscita: errore del database locale.';

  @override
  String get syncServerError =>
      'Sincronizzazione non riuscita: errore del server.';

  @override
  String get showPassword => 'Mostra password';

  @override
  String get hidePassword => 'Nascondi password';

  @override
  String get webdav_error_invalidConfig =>
      'Configurazione WebDAV non valida: controlla indirizzo, username e cartella.';

  @override
  String get webdav_error_authentication =>
      'Credenziali WebDAV rifiutate: controlla username e password app. Con la verifica in due passaggi serve una password app.';

  @override
  String get webdav_error_forbidden =>
      'Accesso WebDAV negato: permessi insufficienti o cartella in sola lettura.';

  @override
  String get webdav_error_notFound =>
      'Cartella WebDAV non trovata: controlla indirizzo e cartella.';

  @override
  String get webdav_error_notWebDav =>
      'Il server non sembra offrire WebDAV a questo indirizzo.';

  @override
  String get webdav_error_parentMissing =>
      'Percorso WebDAV incompleto: manca una cartella genitore.';

  @override
  String get webdav_error_preconditionFailed =>
      'Sincronizzazione non riuscita: la libreria remota è cambiata durante il giro, riprova.';

  @override
  String get webdav_error_locked =>
      'Sincronizzazione non riuscita: risorsa bloccata dal server, riprova tra poco.';

  @override
  String get webdav_error_tooLarge =>
      'Un file è troppo grande per il server WebDAV.';

  @override
  String get webdav_error_rateLimited =>
      'Sincronizzazione non riuscita: limite di richieste raggiunto, riprova tra poco.';

  @override
  String get webdav_error_quotaExceeded =>
      'Sincronizzazione sospesa: spazio di archiviazione esaurito nella cartella cloud.';

  @override
  String get webdav_error_redirect =>
      'L\'indirizzo WebDAV è cambiato (redirect): riconfigura il collegamento con il nuovo indirizzo.';

  @override
  String get webdav_error_serverError =>
      'Sincronizzazione non riuscita: server temporaneamente occupato.';

  @override
  String get webdav_error_httpError =>
      'Sincronizzazione non riuscita: errore del server WebDAV.';

  @override
  String get webdav_error_network =>
      'Sincronizzazione non riuscita: server non raggiungibile.';

  @override
  String get webdav_error_tls =>
      'Connessione sicura non riuscita: certificato del server non valido o non verificabile.';

  @override
  String get webdav_error_digestOnly =>
      'Il server offre solo autenticazione Digest, non supportata: serve Basic con password app.';

  @override
  String get webdav_error_localError =>
      'Sincronizzazione non riuscita: errore locale durante il trasferimento di un file.';

  @override
  String get webdav_error_timeout =>
      'Sincronizzazione non riuscita: tempo scaduto durante la connessione al server.';

  @override
  String get webdav_error_invalidResponse =>
      'Sincronizzazione non riuscita: risposta del server non valida.';

  @override
  String get webdav_error_unsupportedFormat =>
      'La libreria remota usa un formato più recente: aggiorna Scripta per sincronizzarla.';

  @override
  String get webdav_error_checksumMismatch =>
      'Sincronizzazione sospesa: dati remoti corrotti o incompleti. Dati locali conservati.';

  @override
  String get webdav_error_validation =>
      'Sincronizzazione sospesa: dati remoti non validi. Dati locali conservati.';

  @override
  String get webdav_error_internal =>
      'Sincronizzazione non riuscita: errore interno.';

  @override
  String get webdav_connect_error_manifestMissingWithFiles =>
      'Sincronizzazione sospesa: nella cartella ci sono file ma manca il manifest Scripta. Dati locali conservati.';

  @override
  String get webdav_connect_error_manifestUnreadable =>
      'Sincronizzazione sospesa: manifest remoto illeggibile. Dati locali conservati.';

  @override
  String get webdav_connect_error_vaultMismatch =>
      'Sincronizzazione sospesa: la cartella contiene una libreria diversa da quella di questo dispositivo.';

  @override
  String get webdav_connect_error_confirmationRequired =>
      'Collegamento annullato: conferma richiesta.';

  @override
  String get webdav_connect_error_accountSwitchConfirmationRequired =>
      'Sincronizzazione sospesa: l\'account salvato non corrisponde ai dati locali. Ricollega per confermare.';

  @override
  String get webdav_connect_error_localNetworkPermissionDenied =>
      'Accesso alla rete locale negato. Consenti a Scripta di accedere ai dispositivi sulla rete locale (Impostazioni, App, Scripta, Autorizzazioni, Dispositivi nelle vicinanze) per raggiungere un server WebDAV in LAN.';

  @override
  String get webdav_connect_error_localStateUnreadable =>
      'Sincronizzazione sospesa per proteggere i dati: lo stato di sincronizzazione locale di questa connessione è illeggibile o è stato scritto da una versione più recente di Scripta. Nulla è stato adottato o cancellato in automatico.';

  @override
  String get webdav_connect_error_localStateInconsistent =>
      'Sincronizzazione sospesa per proteggere i dati: lo stato di sincronizzazione locale di questa connessione è incompleto. Nulla è stato adottato o cancellato in automatico.';

  @override
  String get webdav_connect_error_remoteStateRegressed =>
      'Sincronizzazione sospesa per proteggere i dati: la libreria nella cartella cloud sembra più vecchia o diversa da quella sincronizzata da questo dispositivo (ad esempio dopo un ripristino del server da backup). Nulla è stato adottato o cancellato in automatico.';

  @override
  String get webdavStateRecoveryTitle =>
      'Recupera lo stato di sincronizzazione';

  @override
  String get webdavStateRecoveryMessage =>
      'Puoi azzerare solo lo stato di sincronizzazione di questo dispositivo per questa connessione e sincronizzare di nuovo come la prima volta. Note e allegati non vengono cancellati.';

  @override
  String get webdavStateRecoveryAction => 'Azzera lo stato e riprova';

  @override
  String get webdavStateRecoveryConfirmTitle =>
      'Azzerare lo stato di sincronizzazione locale?';

  @override
  String get webdavStateRecoveryConfirmMessage =>
      'Verrà azzerato solo lo stato di sincronizzazione salvato su questo dispositivo per questa connessione. Note e allegati su questo dispositivo e nella cartella cloud non vengono cancellati.\n\nLa prossima sincronizzazione unirà i due lati come un primo sync: possono nascere copie di conflitto ed elementi cancellati altrove possono ricomparire. Se l\'unione dovesse cancellare molti elementi, Scripta chiederà comunque prima una conferma.';

  @override
  String get webdavStateRecoveryConfirmAction => 'Azzera lo stato';

  @override
  String get logoutAllDevices => 'Esci da tutti i dispositivi';

  @override
  String get logoutAllDevicesConfirmTitle => 'Uscire da tutti i dispositivi?';

  @override
  String get logoutAllDevicesConfirmMessage =>
      'Verrai disconnesso da tutti i dispositivi, incluso questo. Dovrai effettuare di nuovo l\'accesso.';

  @override
  String get logoutAllDevicesConfirmAction => 'Esci da tutti';

  @override
  String get logoutAllDevicesSuccess => 'Disconnesso da tutti i dispositivi.';

  @override
  String get logoutAllDevicesFailed =>
      'Sessione locale chiusa, ma non è stato possibile revocare le altre sessioni.';

  @override
  String get lastSync => 'Ultimo sync';

  @override
  String get never => 'Mai';

  @override
  String get online => 'Online';

  @override
  String get offline => 'Offline';

  @override
  String get syncing => 'Sincronizzazione...';

  @override
  String get syncSuccess => 'Sincronizzazione completata con successo!';

  @override
  String get syncFailed => 'Sincronizzazione fallita (controlla connessione)';

  @override
  String get loginSuccess => 'Accesso riuscito';

  @override
  String get accountSwitchWipeTitle => 'Eliminare i dati locali e accedere?';

  @override
  String accountSwitchWipeMessage(
    int notes,
    int folders,
    int attachments,
    int unsynced,
  ) {
    return 'Accedere con un account o un server diverso eliminerà i dati locali da questo dispositivo.\nNote da eliminare: $notes.\nCartelle da eliminare: $folders.\nAllegati da eliminare: $attachments.\nModifiche non sincronizzate che andrebbero perse definitivamente: $unsynced.\nAnnulla per conservare tutto com’è.';
  }

  @override
  String get accountSwitchWipeAction => 'Elimina e accedi';

  @override
  String get loginCancelledLocalDataKept =>
      'Accesso annullato: dati locali conservati.';

  @override
  String get fullResyncConfirmTitle =>
      'Archivio del server molto più piccolo dei dati locali';

  @override
  String fullResyncConfirmMessage(int notes, int folders, int attachments) {
    return 'Il server dichiara un archivio molto più piccolo di quello di questo dispositivo. La sincronizzazione è sospesa e i dati locali sono conservati finché non decidi.\nNote che applicarlo eliminerebbe da questo dispositivo: $notes.\nCartelle: $folders.\nAllegati: $attachments.';
  }

  @override
  String get fullResyncAcceptAction => 'Applica ed elimina';

  @override
  String get fullResyncKeepLocalAction => 'Conserva i dati locali';

  @override
  String get syncErrorConnection => 'Impossibile connettersi al server';

  @override
  String get syncErrorConnectionHint =>
      'Impossibile connettersi al server. Controlla la connessione e riprova.';

  @override
  String get syncErrorLocalNetworkPermission =>
      'Accesso alla rete locale negato. Consenti a Scripta di accedere ai dispositivi sulla rete locale (Impostazioni, App, Scripta, Autorizzazioni, Dispositivi nelle vicinanze) per raggiungere un server in LAN.';

  @override
  String get syncErrorInvalidResponse =>
      'Risposta del server non valida (JSON malformato)';

  @override
  String get syncErrorInvalidResponseShort => 'Risposta del server non valida';

  @override
  String get syncErrorUrlScheme =>
      'URL del server non valido: deve iniziare con https:// o http:// e indicare un server';

  @override
  String get syncErrorUrlComponents =>
      'URL del server non valido: non includere credenziali, query o frammenti';

  @override
  String get syncErrorUrlInsecure =>
      'URL non sicuro: usa https://. http:// verso nomi di server e indirizzi pubblici è vietato finché l\'impostazione «Blocca HTTP non cifrato verso nomi di server e indirizzi pubblici» è attiva, e le forme di indirizzo ambigue sono rifiutate anche quando è disattiva.';

  @override
  String get syncErrorAuthTimeout =>
      'Tempo scaduto durante la connessione al server';

  @override
  String get syncErrorAuth => 'Errore durante l\'autenticazione';

  @override
  String get syncErrorInvalidCredentials => 'Credenziali non valide';

  @override
  String get syncErrorAccountBlocked =>
      'Account bloccato dall\'amministratore. Contatta l\'assistenza.';

  @override
  String get syncErrorTooManyAttempts =>
      'Troppi tentativi di accesso. Attendi qualche minuto e riprova.';

  @override
  String get syncErrorRefreshTimeout =>
      'Tempo scaduto durante il rinnovo della sessione';

  @override
  String get syncErrorRefreshFailed => 'Impossibile rinnovare la sessione';

  @override
  String get syncErrorSettingsDownload =>
      'Impossibile scaricare le impostazioni remote';

  @override
  String get syncErrorSettingsUpdate =>
      'Impossibile aggiornare le impostazioni utente';

  @override
  String get syncErrorSessionExpired => 'Sessione scaduta o non autorizzata';

  @override
  String get syncErrorForbidden => 'Accesso negato dal server';

  @override
  String get syncErrorRateLimited =>
      'Sincronizzazione temporaneamente limitata. Riprova tra poco.';

  @override
  String get syncErrorServerBusy =>
      'Server temporaneamente occupato, riprovare a breve';

  @override
  String syncErrorRejected(int count) {
    return 'Sincronizzazione rifiutata dal server ($count elementi non validi)';
  }

  @override
  String get syncErrorSyncFailed => 'Errore durante la sincronizzazione';

  @override
  String get syncErrorOrderingReset =>
      'Impossibile eliminare i dati di posizionamento';

  @override
  String get fillRequiredFields => 'Compila tutti i campi richiesti';

  @override
  String get licenseGpl => 'Licenza GPL 3.0';

  @override
  String get openSourceTech => 'Librerie Open Source & Tecnologie:';

  @override
  String get creditFlutter =>
      'Flutter e Dart SDK, flutter_localizations, intl e path';

  @override
  String get creditDrift =>
      'Database locale sqflite + sqflite_common_ffi (SQLite)';

  @override
  String get creditSecureStorage =>
      'flutter_secure_storage su Keystore/Keychain per token JWT';

  @override
  String get creditRiverpod =>
      'flutter_riverpod per stato reattivo e dependency injection';

  @override
  String get creditMarkdown =>
      'flutter_md e flutter_math_fork per Markdown, GFM e formule';

  @override
  String get creditStorage =>
      'shared_preferences e path_provider per preferenze e file locali';

  @override
  String get creditFonts =>
      'Inter e JetBrains Mono inclusi (SIL OFL) per la tipografia';

  @override
  String get creditSyncArchive =>
      'http, archive e file_picker per API REST, ZIP e file';

  @override
  String get creditUtility =>
      'uuid e url_launcher per identificatori e link esterni';

  @override
  String get replayTutorial => 'Rivedi Tutorial Iniziale';

  @override
  String get githubRepo => 'Repository GitHub';

  @override
  String get searchInNote => 'Cerca nella nota...';

  @override
  String get previousMatch => 'Corrispondenza precedente';

  @override
  String get nextMatch => 'Corrispondenza successiva';

  @override
  String get closeSearch => 'Chiudi ricerca';

  @override
  String get noMatchesFound => 'Nessun risultato';

  @override
  String get back => 'Indietro';

  @override
  String get readingEmptyTitle => 'Ancora nessun contenuto';

  @override
  String get readingEmptyHint =>
      'Questa nota è vuota. Passa a Modifica per iniziare a scrivere.';

  @override
  String get readingEmptyAction => 'Modifica nota';

  @override
  String get readingOutline => 'Indice';

  @override
  String get readingBackToTop => 'Torna in cima';

  @override
  String get texSyntaxError => 'Errore di sintassi TeX';

  @override
  String get copyLatex => 'Copia LaTeX';

  @override
  String get latexCopied => 'LaTeX copiato';

  @override
  String updatedOn(String date) {
    return 'Aggiornata il $date';
  }

  @override
  String noteStats(int words, int minutes) {
    return '$words parole · $minutes min';
  }
}
