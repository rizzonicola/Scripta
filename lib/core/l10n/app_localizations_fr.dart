// ignore_for_file: deprecated_member_use

// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for French (`fr`).
class AppLocalizationsFr extends AppLocalizations {
  AppLocalizationsFr([String locale = 'fr']) : super(locale);

  @override
  String get appName => 'Scripta';

  @override
  String get allNotes => 'Toutes les Notes';

  @override
  String get folders => 'Dossiers';

  @override
  String get newFolder => 'Nouveau Dossier';

  @override
  String get newSubfolder => 'Nouveau Sous-dossier';

  @override
  String get folderName => 'Nom du Dossier';

  @override
  String get renameFolder => 'Renommer le Dossier';

  @override
  String get deleteFolder => 'Supprimer le Dossier';

  @override
  String deleteFolderConfirmationWithCounts(
    String name,
    int notes,
    int attachments,
  ) {
    return 'Supprimer « $name » ? $notes notes et $attachments pièces jointes dans ce dossier et ses sous-dossiers seront aussi supprimées sur cet appareil et vos autres appareils. Cette action est irréversible.';
  }

  @override
  String get cancel => 'Annuler';

  @override
  String get confirm => 'Confirmer';

  @override
  String get save => 'Enregistrer';

  @override
  String get saveErrorTitle => 'Échec de l\'enregistrement';

  @override
  String get saveErrorBody =>
      'Les modifications restent en mémoire. Nouvelle tentative automatique en cours.';

  @override
  String get retry => 'Réessayer';

  @override
  String get searchNotes => 'Rechercher des notes...';

  @override
  String get newNote => 'Nouvelle Note';

  @override
  String get noNotes => 'Aucune note pour le moment';

  @override
  String get noNotesFound => 'Aucune note ne correspond à la recherche';

  @override
  String get createFirstNote => 'Créez votre première note pour commencer';

  @override
  String get untitledNote => 'Note sans titre';

  @override
  String get writeMarkdownHere => 'Commencez à écrire en markdown ici...';

  @override
  String get readOnly => 'Lecture Seule';

  @override
  String get edit => 'Édition';

  @override
  String get focusMode => 'Mode Focus';

  @override
  String get exitFocusMode => 'Quitter le Mode Focus';

  @override
  String get undo => 'Annuler';

  @override
  String get redo => 'Rétablir';

  @override
  String get bold => 'Gras';

  @override
  String get italic => 'Italique';

  @override
  String get heading1 => 'Titre 1';

  @override
  String get heading2 => 'Titre 2';

  @override
  String get heading3 => 'Titre 3';

  @override
  String get bulletList => 'Liste à Puces';

  @override
  String get numberedList => 'Liste Numérotée';

  @override
  String get table => 'Tableau';

  @override
  String get link => 'Lien';

  @override
  String get codeBlock => 'Bloc de Code';

  @override
  String get codeCopied => 'Copié !';

  @override
  String get taskList => 'Liste de Tâches';

  @override
  String get settings => 'Paramètres';

  @override
  String get theme => 'Thème';

  @override
  String get themeSystem => 'Système par Défaut';

  @override
  String get themeLight => 'Clair';

  @override
  String get themeDark => 'Sombre';

  @override
  String get themePalette => 'Palette de Couleurs';

  @override
  String get sortBy => 'Trier par';

  @override
  String get sortUpdatedDesc => 'Dernière modification (Plus récents)';

  @override
  String get sortUpdatedAsc => 'Dernière modification (Plus anciens)';

  @override
  String get sortCreatedDesc => 'Date de création (Plus récents)';

  @override
  String get sortCreatedAsc => 'Date de création (Plus anciens)';

  @override
  String get sortTitleAsc => 'Titre (A à Z)';

  @override
  String get sortTitleDesc => 'Titre (Z à Z)';

  @override
  String get sortCustom => 'Personnalisé (Glisser-déposer)';

  @override
  String get language => 'Langue';

  @override
  String get languageSystem => 'Système par Défaut';

  @override
  String get languageEn => 'English';

  @override
  String get languageIt => 'Italiano';

  @override
  String get languageFr => 'Français';

  @override
  String get typography => 'Typographie';

  @override
  String get fontFamily => 'Police d’écriture';

  @override
  String get applyFontToInterface => 'Appliquer à toute l’interface';

  @override
  String get applyFontToInterfaceDescription =>
      'Désactivé, seul l’éditeur utilise la police choisie ; l’interface reste en Inter.';

  @override
  String get fontSize => 'Taille de Police';

  @override
  String get lineHeight => 'Interligne';

  @override
  String get hapticFeedback => 'Retour Haptique';

  @override
  String get about => 'À Propos & Crédits';

  @override
  String get aboutDescription =>
      'Scripta est un outil d\'écriture minimaliste pour la prise de notes en Markdown, conçu pour l\'élégance et la fluidité.';

  @override
  String get openSourceLicenses => 'Licences Open Source';

  @override
  String get version => 'Version';

  @override
  String get onboardingWelcomeTitle => 'Bienvenue sur Scripta';

  @override
  String get onboardingWelcomeDesc =>
      'Un espace d\'écriture moderne et sans distraction, conçu exclusivement pour le pur Markdown.';

  @override
  String get onboardingDualTitle => 'Puissance Dual Mode';

  @override
  String get onboardingDualDesc =>
      'Basculez facilement entre écriture libre et rendu haute fidélité en Lecture Seule avec sélection de texte native et copie de code en un clic.';

  @override
  String get onboardingFocusTitle => 'Immersion Totale Focus';

  @override
  String get onboardingFocusDesc =>
      'Un clic pour masquer toutes les barres et ne garder que l\'essentiel en plein écran.';

  @override
  String get onboardingFoldersTitle => 'Organisation en Arborescence';

  @override
  String get onboardingFoldersDesc =>
      'Structurez vos idées avec des dossiers et sous-dossiers illimités, tri personnalisé et recherche instantanée.';

  @override
  String get getStarted => 'Commencer';

  @override
  String get next => 'Suivant';

  @override
  String get skip => 'Passer';

  @override
  String get delete => 'Supprimer';

  @override
  String get deleteNoteConfirmationTitle => 'Supprimer la note';

  @override
  String get deleteNoteConfirmation =>
      'Êtes-vous sûr de vouloir supprimer cette note ? Cette action est irréversible.';

  @override
  String get accountServerSection => 'SYNCHRONISATION';

  @override
  String get syncTogglesSection => 'DÉCLENCHEURS DE SYNCHRONISATION';

  @override
  String get syncSecuritySection => 'SÉCURITÉ';

  @override
  String get manualSync => 'Synchronisation Manuelle';

  @override
  String get manualSyncDesc =>
      'Démarrer une synchronisation bidirectionnelle immédiate';

  @override
  String get syncNow => 'Synchroniser';

  @override
  String get syncOnAppLaunch => 'Au lancement de l\'application';

  @override
  String get syncOnAppLaunchDesc =>
      'Télécharger les notes et préférences au démarrage de l\'app';

  @override
  String get syncOnAppLifecycle => 'À la fermeture / arrière-plan';

  @override
  String get syncOnAppLifecycleDesc =>
      'Synchroniser les modifications lorsque l\'application est mise en pause, en arrière-plan ou fermée';

  @override
  String get syncOnNoteSwitch =>
      'À la fermeture de l\'éditeur / changement de note';

  @override
  String get syncOnNoteSwitchDesc =>
      'Synchroniser dès que vous changez de note ou quittez l\'éditeur';

  @override
  String get syncOnInactivity => 'Automatique en cas d\'inactivité (Debounce)';

  @override
  String get syncOnInactivityDesc =>
      'Synchroniser automatiquement après un délai d\'inactivité';

  @override
  String get inactivityInterval => 'Intervalle d\'inactivité';

  @override
  String get seconds => 'secondes';

  @override
  String get inactivityMinDefault => 'Minimum : 10s • Défaut : 30s';

  @override
  String get syncOrdering => 'Synchroniser l\'ordre';

  @override
  String get syncOrderingDesc =>
      'Gardez l\'ordre des dossiers, l\'ordre manuel des notes et les critères de tri alignés sur tous vos appareils';

  @override
  String get deleteOrderingData => 'Supprimer les données de positionnement';

  @override
  String get deleteOrderingDataConfirmTitle =>
      'Supprimer les données de positionnement ?';

  @override
  String get deleteOrderingDataConfirmMessage =>
      'L\'ordre des dossiers et des notes ainsi que les critères de tri seront réinitialisés sur tous les appareils liés à ce compte.';

  @override
  String get deleteOrderingDataAction => 'Supprimer les données';

  @override
  String get orderingDataDeleted => 'Données de positionnement supprimées';

  @override
  String get orderingResetFailed =>
      'Impossible de supprimer les données de positionnement';

  @override
  String get orderingResetSyncOrderingOff =>
      'Réactivez la synchronisation de l\'ordre pour supprimer les données de positionnement';

  @override
  String get quotaExceededTitle => 'Synchronisation suspendue';

  @override
  String get quotaExceededMessage =>
      'L\'espace de stockage de votre compte est plein. Les modifications restent sur cet appareil et seront synchronisées dès que vous libérerez de l\'espace ou que l\'administrateur augmentera le quota.';

  @override
  String get quotaExceededSnack =>
      'Synchronisation suspendue : quota de stockage du compte atteint.';

  @override
  String get storageUsageLabel => 'Espace utilisé';

  @override
  String get serverUrlLabel => 'URL du serveur backend';

  @override
  String get usernameLabel => 'Nom d\'utilisateur';

  @override
  String get passwordLabel => 'Mot de passe';

  @override
  String get connectLogin => 'Connexion au serveur';

  @override
  String get lanHttpWarningTitle =>
      'Connexion non chiffrée sur le réseau local ou le VPN';

  @override
  String get lanHttpWarningMessage =>
      'Ce serveur est joint en http:// sur votre réseau local ou votre VPN : votre mot de passe, votre jeton d\'accès, vos notes et vos pièces jointes circulent sans chiffrement et peuvent être lus ou modifiés par toute personne sur le même réseau. Ne continuez que sur un réseau de confiance.';

  @override
  String get lanHttpConfirmAction => 'Se connecter quand même';

  @override
  String get publicHttpWarningTitle =>
      'HTTP non chiffré : il peut s\'agir d\'Internet public';

  @override
  String get publicHttpWarningMessage =>
      'Cette adresse est un nom de serveur ou une adresse publique jointe en http://, hors de la liste du réseau local : elle peut se trouver sur Internet public. Votre mot de passe, votre jeton d\'accès, vos notes et vos pièces jointes circulent en clair et peuvent être lus, copiés ou modifiés par toute personne sur le trajet, sans aucune garantie sur l\'identité du serveur. Utilisez https:// dès que possible.';

  @override
  String get blockUnencryptedHttpTitle =>
      'Bloquer HTTP non chiffré vers les noms de serveur et les adresses publiques';

  @override
  String get blockUnencryptedHttpOnDesc =>
      'Activé : http:// vers les noms de serveur et les adresses publiques est bloqué pour chaque adresse, présente et future, pour le serveur Scripta comme pour WebDAV, jusqu\'à désactivation. Seuls https://, le loopback et les adresses numériques privées locales ou VPN (et les noms locaux comme nas.local, nas.home.arpa et nas.ts.net) restent autorisés ; http:// local non chiffré affiche toujours des avertissements.';

  @override
  String get blockUnencryptedHttpOffDesc =>
      'Désactivé : http:// est aussi autorisé vers les noms de serveur et les adresses publiques sur Internet, pour chaque adresse, présente et future, pour le serveur Scripta comme pour WebDAV, jusqu\'à réactivation. Les identifiants, les notes et les pièces jointes peuvent circuler en clair. Réactivez-le si vous n\'acceptez pas pleinement ce risque.';

  @override
  String get blockUnencryptedHttpOffWarningTitle =>
      'Protection désactivée : HTTP non chiffré vers Internet public autorisé';

  @override
  String get blockUnencryptedHttpOffWarningMessage =>
      'http:// vers les noms de serveur et les adresses publiques est autorisé pour le serveur Scripta et pour WebDAV. Mots de passe, mots de passe d\'application, jetons d\'accès, notes et pièces jointes peuvent circuler en clair sur Internet et être lus, copiés ou modifiés par toute personne sur le trajet, sans aucune garantie sur l\'identité du serveur. Elle reste désactivée jusqu\'à réactivation.';

  @override
  String get blockUnencryptedHttpDisableTitle =>
      'Autoriser HTTP non chiffré vers les noms de serveur et les adresses publiques ?';

  @override
  String get blockUnencryptedHttpDisableClearTextTitle =>
      'Identifiants, notes et pièces jointes en clair sur Internet';

  @override
  String get blockUnencryptedHttpDisableClearTextMessage =>
      'Votre mot de passe, votre mot de passe d\'application et votre jeton d\'accès, ainsi que vos notes et pièces jointes, circulent sans chiffrement. Toute personne sur le trajet peut les lire, les copier et les modifier.';

  @override
  String get blockUnencryptedHttpDisableImpersonationTitle =>
      'Aucune garantie sur l\'identité du serveur';

  @override
  String get blockUnencryptedHttpDisableImpersonationMessage =>
      'Un faux serveur ou une redirection DNS peut usurper votre serveur, recueillir vos identifiants et fournir des données altérées à Scripta.';

  @override
  String get blockUnencryptedHttpDisableScopeTitle =>
      'Les deux transports, chaque adresse, jusqu\'à réactivation';

  @override
  String get blockUnencryptedHttpDisableScopeMessage =>
      'Serveur Scripta et WebDAV : chaque connexion http://, présente et future. La désactiver à nouveau demandera à nouveau cette confirmation.';

  @override
  String get blockUnencryptedHttpDisableRedirectTitle =>
      'Une redirection vers https:// ne vous protège pas';

  @override
  String get blockUnencryptedHttpDisableRedirectMessage =>
      'La première requête http:// a déjà été envoyée en clair, identifiants inclus.';

  @override
  String get blockUnencryptedHttpDisableAction =>
      'Désactiver et autoriser HTTP public';

  @override
  String get blockUnencryptedHttpDisableDetailTitle => 'À savoir également';

  @override
  String blockUnencryptedHttpDisableActionWait(int seconds) {
    return 'Désactiver et autoriser HTTP public ($seconds s)';
  }

  @override
  String get blockUnencryptedHttpDisableWaitSemantics =>
      'Désactiver et autoriser HTTP public. Attendez 5 secondes : lisez les avertissements, puis confirmez.';

  @override
  String get blockUnencryptedHttpDisableReadySemantics =>
      'Attente terminée : Désactiver et autoriser HTTP public est maintenant disponible.';

  @override
  String get blockUnencryptedHttpDisablePersistFailed =>
      'Impossible d\'enregistrer ce changement : la protection reste activée. Réessayez.';

  @override
  String get blockUnencryptedHttpEnablePersistFailed =>
      'La protection est activée pour le moment, mais ce changement n\'a pas pu être enregistré et pourrait être annulé au redémarrage de l\'application. Désactivez-la puis réactivez-la pour réessayer.';

  @override
  String get httpBlockedBySettingHintTitle =>
      'Bloqué : http:// vers un nom de serveur ou une adresse publique';

  @override
  String get httpBlockedBySettingHintMessage =>
      'Le réglage « Bloquer HTTP non chiffré vers les noms de serveur et les adresses publiques » est activé, cette adresse sera donc refusée. Utilisez https:// ou une adresse privée locale numérique, ou désactivez ce réglage dans la section Sécurité ci-dessous, uniquement si vous acceptez que les identifiants, les notes et les pièces jointes circulent en clair sur Internet.';

  @override
  String get httpAmbiguousFormTitle =>
      'Cette forme d\'adresse est toujours refusée';

  @override
  String get httpAmbiguousFormMessage =>
      'Cette adresse http:// utilise une forme d\'hôte numérique ambiguë ou invalide (par exemple 3232235521 ou 192.168.001.1) que différents systèmes peuvent lire comme des adresses différentes. Scripta la refuse toujours, même avec le réglage de sécurité désactivé. Utilisez https://, un nom de serveur ou une adresse numérique canonique comme 192.168.1.1.';

  @override
  String get connectedHttpBlockedTitle =>
      'Connexion bloquée par le réglage « Bloquer HTTP non chiffré vers les noms de serveur et les adresses publiques »';

  @override
  String get connectedHttpBlockedMessage =>
      'Cette connexion utilise http:// vers un nom de serveur ou une adresse publique : la synchronisation est donc arrêtée tant que ce réglage est activé. Utilisez https://, ou désactivez le réglage dans la section Sécurité ci-dessous uniquement si vous acceptez que les identifiants, les notes et les pièces jointes circulent en clair sur Internet.';

  @override
  String get syncErrorHttpBlockedBySetting =>
      'Connexion bloquée : http:// vers un nom de serveur ou une adresse publique est bloqué par le réglage « Bloquer HTTP non chiffré vers les noms de serveur et les adresses publiques ». Utilisez https:// ou une adresse privée locale numérique, ou désactivez ce réglage dans les paramètres de synchronisation.';

  @override
  String get webdav_connect_error_httpBlockedBySetting =>
      'Connexion bloquée : http:// vers un nom de serveur ou une adresse publique est bloqué par le réglage « Bloquer HTTP non chiffré vers les noms de serveur et les adresses publiques ». Utilisez https:// ou une adresse privée locale numérique, ou désactivez ce réglage dans les paramètres de synchronisation.';

  @override
  String get disconnect => 'Déconnexion';

  @override
  String get notConnected => 'Non connecté';

  @override
  String get transportBackend => 'Serveur Scripta';

  @override
  String get transportWebDav => 'WebDAV';

  @override
  String get transportBackendDesc => 'Votre serveur Scripta dédié';

  @override
  String get transportWebDavDesc =>
      'Nextcloud ou un autre cloud à vous (WebDAV)';

  @override
  String get transportBackendChip => 'SERVEUR SCRIPTA';

  @override
  String get transportWebDavChip => 'WEBDAV';

  @override
  String get cloudAddressLabel => 'Adresse de votre cloud';

  @override
  String get cloudAddressHelper =>
      'Collez l\'adresse de votre Nextcloud : nous nous occupons du reste.';

  @override
  String get appPasswordLabel => 'Mot de passe d\'application';

  @override
  String get appPasswordHelpTitle =>
      'Comment créer un mot de passe d\'application';

  @override
  String get appPasswordHelpSteps =>
      'Sur Nextcloud : Paramètres → Personnel → Sécurité → Appareils et sessions, puis créez un nouveau mot de passe d\'application et collez-le ici.\n• Avec l\'authentification à deux facteurs, votre mot de passe principal est refusé : un mot de passe d\'application est requis.\n• Si le mot de passe d\'application est affiché en groupes séparés par des espaces, collez-le tel quel : les espaces sont supprimés automatiquement.\n• Sur d\'autres clouds WebDAV, créez un mot de passe d\'application dédié ou un sous-compte si disponible.';

  @override
  String get webdavAdvancedOptions => 'Options avancées';

  @override
  String get webdavFolderLabel => 'Nom du dossier';

  @override
  String get webdavFolderHelper =>
      'Dossier dédié aux notes Scripta dans votre cloud.';

  @override
  String get webdavConnectAction => 'Connecter et synchroniser';

  @override
  String get webdavCheckingPhase => 'Connexion et vérification du dossier…';

  @override
  String get webdavSyncingPhase => 'Synchronisation…';

  @override
  String get webdavPlainNotesNotice =>
      'Les notes sont stockées en clair dans votre dossier cloud';

  @override
  String get webdavDisconnectTitle => 'Déconnecter WebDAV ?';

  @override
  String get webdavDisconnectMessage =>
      'Vos notes restent intactes sur cet appareil et dans votre dossier cloud. Scripta oublie uniquement les identifiants de cette connexion.';

  @override
  String get webdavDisconnectFailed =>
      'Échec de la déconnexion : les identifiants WebDAV n\'ont pas été supprimés. Réessayez.';

  @override
  String get webdavLanHttpWarningTitle =>
      'Connexion non chiffrée sur le réseau local ou le VPN';

  @override
  String get webdavLanHttpWarningMessage =>
      'Ce cloud est joint en http:// sur votre réseau local ou votre VPN : votre mot de passe d\'application, vos notes et vos pièces jointes circulent sans chiffrement et peuvent être lus ou modifiés par toute personne sur le même réseau. Ne continuez que sur un réseau de confiance et utilisez un mot de passe d\'application dédié, révocable à tout moment.';

  @override
  String get webdavPublicHttpWarningTitle =>
      'HTTP non chiffré : il peut s\'agir d\'Internet public';

  @override
  String get webdavPublicHttpWarningMessage =>
      'Cette adresse est un nom de serveur ou une adresse publique jointe en http://, hors de la liste du réseau local : elle peut se trouver sur Internet public. Votre mot de passe d\'application, vos notes et vos pièces jointes circulent en clair et peuvent être lus, copiés ou modifiés par toute personne sur le trajet, sans aucune garantie sur l\'identité du serveur. Utilisez https:// dès que possible et un mot de passe d\'application dédié, révocable à tout moment.';

  @override
  String get webdavCredentialConfirmTitle =>
      'Envoyer les identifiants à cet hôte ?';

  @override
  String webdavCredentialConfirmMessage(String host, String folder) {
    return 'Votre nom d\'utilisateur et votre mot de passe d\'application seront envoyés uniquement à $host, pour le dossier « $folder ». Utilisez un mot de passe d\'application dédié à Scripta, révocable à tout moment sans changer votre mot de passe principal.';
  }

  @override
  String get webdavSendCredentialsAction => 'Envoyer et vérifier';

  @override
  String get webdavPreviewTitle => 'Aperçu de la première synchronisation';

  @override
  String webdavPreviewCounts(int local, int remote) {
    return 'Notes sur cet appareil : $local.\nNotes déjà dans le dossier cloud : $remote.\nElles seront fusionnées : rien n’est écrasé silencieusement.';
  }

  @override
  String webdavPreviewRemoteTotals(
    int notes,
    String noteBytes,
    int attachments,
    String attachmentBytes,
  ) {
    return 'Bibliothèque distante : $notes notes ($noteBytes), $attachments pièces jointes ($attachmentBytes).';
  }

  @override
  String webdavPreviewRemoteEmpty(int local) {
    return 'Le dossier cloud est vide.\nNotes à envoyer depuis cet appareil : $local.';
  }

  @override
  String get webdavPreviewUnknownFiles =>
      'Le dossier contient aussi des fichiers qui ne sont pas des notes Scripta. Un dossier dédié est recommandé ; ces fichiers ne seront pas touchés.';

  @override
  String get webdavPreviewVaultMismatch =>
      'Ce dossier appartient à une autre bibliothèque Scripta. La connexion peut exiger le remplacement de la bibliothèque locale : une confirmation vous sera demandée avant toute suppression.';

  @override
  String get webdavPreviewAccountSwitch =>
      'Il s\'agit d\'un compte ou d\'un cloud différent de celui utilisé précédemment sur cet appareil. Une confirmation vous sera demandée avant toute suppression de données locales.';

  @override
  String get webdavPreviewMemoryOnly =>
      'Les identifiants ne peuvent pas être stockés de façon sécurisée sur cet appareil : ils resteront uniquement en mémoire et vous devrez les saisir à nouveau après le redémarrage de l\'application.';

  @override
  String get webdavConnectedSuccess =>
      'WebDAV connecté : synchronisation terminée.';

  @override
  String get requiredField => 'Champ requis';

  @override
  String get webdavAddressInvalid =>
      'Saisissez une adresse cloud valide commençant par https:// ou http://.';

  @override
  String get webdavAddressComponentsInvalid =>
      'Retirez les identifiants, les paramètres de requête et les fragments de l’adresse cloud.';

  @override
  String get webdavAddressInsecure =>
      'Adresse cloud non sécurisée : utilisez https:// pour cette adresse. http:// vers les noms de serveur et les adresses publiques est bloqué tant que le réglage « Bloquer HTTP non chiffré vers les noms de serveur et les adresses publiques » est activé, et les formes d\'adresse ambiguës sont refusées même quand il est désactivé.';

  @override
  String get webdavUsernameInvalid =>
      'Saisissez un nom d’utilisateur valide, sans barres obliques ni caractères de contrôle.';

  @override
  String get webdavFolderInvalid =>
      'Saisissez un seul nom de dossier, sans barres obliques ni point final.';

  @override
  String webdavPreviewFolderWillBeCreated(String folder) {
    return 'Dossier à créer dans votre cloud : « $folder ».';
  }

  @override
  String get webdavPreviewManifestRecovered =>
      'Le manifeste Scripta principal est illisible : la copie précédente valide sera utilisée.';

  @override
  String webdavPreviewQuota(String used, String available) {
    return 'Espace cloud déclaré par le serveur — utilisé : $used ; disponible : $available.';
  }

  @override
  String webdavPreviewQuotaUsed(String used) {
    return 'Espace cloud déclaré par le serveur — utilisé : $used.';
  }

  @override
  String webdavPreviewQuotaAvailable(String available) {
    return 'Espace cloud déclaré par le serveur — disponible : $available.';
  }

  @override
  String get webdavConnectStillWorking =>
      'Opération toujours en cours… Elle peut prendre du temps sur une connexion lente. Gardez Scripta ouvert ; l’annulation n’est pas disponible pendant cette vérification.';

  @override
  String get backendDisconnectTitle => 'Déconnecter le serveur Scripta ?';

  @override
  String get backendDisconnectMessage =>
      'Vos notes restent sur cet appareil. Scripta fermera cette session et oubliera ses identifiants ; vous devrez vous reconnecter pour rétablir la connexion.';

  @override
  String get webdavQuotaExceededMessage =>
      'L’espace de stockage déclaré par votre cloud est plein. Les modifications restent sur cet appareil et seront synchronisées dès que de l’espace sera à nouveau disponible.';

  @override
  String get webdavMemoryOnlyNotice =>
      'Les identifiants restent uniquement en mémoire sur cet appareil : vous devrez les saisir à nouveau après le redémarrage de l’application.';

  @override
  String get syncCancelledLocalDataKept =>
      'Connexion annulée : données locales conservées.';

  @override
  String get syncCompletedWithPending =>
      'Synchronisation terminée, avec certains éléments encore en attente.';

  @override
  String get syncFullResyncKept =>
      'Synchronisation suspendue : données locales conservées. Le serveur déclare une archive beaucoup plus petite que celle de cet appareil.';

  @override
  String get syncRejectedGeneric =>
      'Échec de la synchronisation : certains éléments ne sont pas valides pour le serveur.';

  @override
  String get syncLocalError =>
      'Échec de la synchronisation : erreur de la base de données locale.';

  @override
  String get syncServerError =>
      'Échec de la synchronisation : erreur du serveur.';

  @override
  String get showPassword => 'Afficher le mot de passe';

  @override
  String get hidePassword => 'Masquer le mot de passe';

  @override
  String get webdav_error_invalidConfig =>
      'Configuration WebDAV non valide : vérifiez l\'adresse, le nom d\'utilisateur et le dossier.';

  @override
  String get webdav_error_authentication =>
      'Identifiants WebDAV refusés : vérifiez le nom d\'utilisateur et le mot de passe d\'application. Avec l\'authentification à deux facteurs, un mot de passe d\'application est requis.';

  @override
  String get webdav_error_forbidden =>
      'Accès WebDAV refusé : autorisations insuffisantes ou dossier en lecture seule.';

  @override
  String get webdav_error_notFound =>
      'Dossier WebDAV introuvable : vérifiez l\'adresse et le dossier.';

  @override
  String get webdav_error_notWebDav =>
      'Le serveur ne semble pas offrir WebDAV à cette adresse.';

  @override
  String get webdav_error_parentMissing =>
      'Chemin WebDAV incomplet : un dossier parent est manquant.';

  @override
  String get webdav_error_preconditionFailed =>
      'Échec de la synchronisation : la bibliothèque distante a changé pendant l\'opération, réessayez.';

  @override
  String get webdav_error_locked =>
      'Échec de la synchronisation : ressource verrouillée par le serveur, réessayez bientôt.';

  @override
  String get webdav_error_tooLarge =>
      'Un fichier est trop volumineux pour le serveur WebDAV.';

  @override
  String get webdav_error_rateLimited =>
      'Échec de la synchronisation : limite de requêtes atteinte, réessayez bientôt.';

  @override
  String get webdav_error_quotaExceeded =>
      'Synchronisation suspendue : espace de stockage épuisé dans le dossier cloud.';

  @override
  String get webdav_error_redirect =>
      'L\'adresse WebDAV a changé (redirection) : reconfigurez la connexion avec la nouvelle adresse.';

  @override
  String get webdav_error_serverError =>
      'Échec de la synchronisation : serveur temporairement occupé.';

  @override
  String get webdav_error_httpError =>
      'Échec de la synchronisation : erreur du serveur WebDAV.';

  @override
  String get webdav_error_network =>
      'Échec de la synchronisation : serveur injoignable.';

  @override
  String get webdav_error_tls =>
      'Échec de la connexion sécurisée : certificat du serveur non valide ou invérifiable.';

  @override
  String get webdav_error_digestOnly =>
      'Le serveur n\'offre que l\'authentification Digest, non prise en charge : Basic avec mot de passe d\'application requis.';

  @override
  String get webdav_error_localError =>
      'Échec de la synchronisation : erreur locale lors du transfert d\'un fichier.';

  @override
  String get webdav_error_timeout =>
      'Échec de la synchronisation : délai dépassé lors de la connexion au serveur.';

  @override
  String get webdav_error_invalidResponse =>
      'Échec de la synchronisation : réponse du serveur non valide.';

  @override
  String get webdav_error_unsupportedFormat =>
      'La bibliothèque distante utilise un format plus récent : mettez à jour Scripta pour la synchroniser.';

  @override
  String get webdav_error_checksumMismatch =>
      'Synchronisation suspendue : données distantes corrompues ou incomplètes. Données locales conservées.';

  @override
  String get webdav_error_validation =>
      'Synchronisation suspendue : données distantes non valides. Données locales conservées.';

  @override
  String get webdav_error_internal =>
      'Échec de la synchronisation : erreur interne.';

  @override
  String get webdav_connect_error_manifestMissingWithFiles =>
      'Synchronisation suspendue : le dossier contient des fichiers mais le manifeste Scripta est manquant. Données locales conservées.';

  @override
  String get webdav_connect_error_manifestUnreadable =>
      'Synchronisation suspendue : manifeste distant illisible. Données locales conservées.';

  @override
  String get webdav_connect_error_vaultMismatch =>
      'Synchronisation suspendue : le dossier contient une bibliothèque différente de celle de cet appareil.';

  @override
  String get webdav_connect_error_confirmationRequired =>
      'Connexion annulée : confirmation requise.';

  @override
  String get webdav_connect_error_accountSwitchConfirmationRequired =>
      'Synchronisation suspendue : le compte enregistré ne correspond pas aux données locales. Reconnectez-vous pour confirmer.';

  @override
  String get webdav_connect_error_localNetworkPermissionDenied =>
      'Accès au réseau local refusé. Autorisez Scripta à accéder aux appareils de votre réseau local (Paramètres, Applications, Scripta, Autorisations, Appareils à proximité) pour joindre un serveur WebDAV sur votre LAN.';

  @override
  String get webdav_connect_error_localStateUnreadable =>
      'Synchronisation suspendue pour protéger vos données : l\'état de synchronisation local de cette connexion est illisible ou a été écrit par une version plus récente de Scripta. Rien n\'a été adopté ni supprimé automatiquement.';

  @override
  String get webdav_connect_error_localStateInconsistent =>
      'Synchronisation suspendue pour protéger vos données : l\'état de synchronisation local de cette connexion est incomplet. Rien n\'a été adopté ni supprimé automatiquement.';

  @override
  String get webdav_connect_error_remoteStateRegressed =>
      'Synchronisation suspendue pour protéger vos données : la bibliothèque du dossier cloud semble plus ancienne ou différente de celle synchronisée par cet appareil (par exemple après une restauration du serveur depuis une sauvegarde). Rien n\'a été adopté ni supprimé automatiquement.';

  @override
  String get webdavStateRecoveryTitle => 'Récupérer l\'état de synchronisation';

  @override
  String get webdavStateRecoveryMessage =>
      'Vous pouvez réinitialiser uniquement l\'état de synchronisation de cet appareil pour cette connexion et synchroniser à nouveau comme la première fois. Vos notes et pièces jointes ne sont pas supprimées.';

  @override
  String get webdavStateRecoveryAction => 'Réinitialiser l\'état et réessayer';

  @override
  String get webdavStateRecoveryConfirmTitle =>
      'Réinitialiser l\'état de synchronisation local ?';

  @override
  String get webdavStateRecoveryConfirmMessage =>
      'Seul l\'état de synchronisation enregistré sur cet appareil pour cette connexion sera réinitialisé. Les notes et pièces jointes sur cet appareil et dans le dossier cloud ne sont pas supprimées.\n\nLa prochaine synchronisation fusionnera les deux côtés comme une première synchronisation : des copies de conflit peuvent être créées et des éléments supprimés ailleurs peuvent réapparaître. Si la fusion devait supprimer de nombreux éléments, Scripta demandera quand même d\'abord une confirmation.';

  @override
  String get webdavStateRecoveryConfirmAction => 'Réinitialiser l\'état';

  @override
  String get logoutAllDevices => 'Se déconnecter de tous les appareils';

  @override
  String get logoutAllDevicesConfirmTitle =>
      'Se déconnecter de tous les appareils ?';

  @override
  String get logoutAllDevicesConfirmMessage =>
      'Vous serez déconnecté de tous les appareils, y compris celui-ci. Vous devrez vous reconnecter.';

  @override
  String get logoutAllDevicesConfirmAction => 'Tout déconnecter';

  @override
  String get logoutAllDevicesSuccess => 'Déconnecté de tous les appareils.';

  @override
  String get logoutAllDevicesFailed =>
      'Session locale fermée, mais les autres sessions n\'ont pas pu être révoquées.';

  @override
  String get lastSync => 'Dernière synchro';

  @override
  String get never => 'Jamais';

  @override
  String get online => 'En ligne';

  @override
  String get offline => 'Hors ligne';

  @override
  String get syncing => 'Synchronisation...';

  @override
  String get syncSuccess => 'Synchronisation réussie !';

  @override
  String get syncFailed =>
      'Échec de la synchronisation (vérifiez la connexion)';

  @override
  String get loginSuccess => 'Connexion réussie';

  @override
  String get accountSwitchWipeTitle =>
      'Supprimer les données locales et se connecter ?';

  @override
  String accountSwitchWipeMessage(
    int notes,
    int folders,
    int attachments,
    int unsynced,
  ) {
    return 'La connexion avec un autre compte ou serveur supprimera les données locales de cet appareil.\nNotes à supprimer : $notes.\nDossiers à supprimer : $folders.\nPièces jointes à supprimer : $attachments.\nModifications non synchronisées qui seraient perdues définitivement : $unsynced.\nAnnulez pour tout conserver en l’état.';
  }

  @override
  String get accountSwitchWipeAction => 'Supprimer et se connecter';

  @override
  String get loginCancelledLocalDataKept =>
      'Connexion annulée : données locales conservées.';

  @override
  String get fullResyncConfirmTitle =>
      'Archive du serveur bien plus petite que les données locales';

  @override
  String fullResyncConfirmMessage(int notes, int folders, int attachments) {
    return 'Le serveur déclare une archive bien plus petite que celle de cet appareil. La synchronisation est suspendue et les données locales sont conservées jusqu’à votre décision.\nNotes que son application supprimerait de cet appareil : $notes.\nDossiers : $folders.\nPièces jointes : $attachments.';
  }

  @override
  String get fullResyncAcceptAction => 'Appliquer et supprimer';

  @override
  String get fullResyncKeepLocalAction => 'Conserver les données locales';

  @override
  String get syncErrorConnection => 'Impossible de se connecter au serveur';

  @override
  String get syncErrorConnectionHint =>
      'Impossible de se connecter au serveur. Vérifiez votre connexion et réessayez.';

  @override
  String get syncErrorLocalNetworkPermission =>
      'Accès au réseau local refusé. Autorisez Scripta à accéder aux appareils de votre réseau local (Paramètres, Applications, Scripta, Autorisations, Appareils à proximité) pour joindre un serveur sur votre LAN.';

  @override
  String get syncErrorInvalidResponse =>
      'Réponse du serveur invalide (JSON malformé)';

  @override
  String get syncErrorInvalidResponseShort => 'Réponse du serveur invalide';

  @override
  String get syncErrorUrlScheme =>
      'URL du serveur invalide : elle doit commencer par https:// ou http:// et désigner un serveur';

  @override
  String get syncErrorUrlComponents =>
      'URL du serveur invalide : n\'incluez pas d\'identifiants, de paramètres de requête ni de fragment';

  @override
  String get syncErrorUrlInsecure =>
      'URL non sécurisée : utilisez https://. http:// vers les noms de serveur et les adresses publiques est bloqué tant que le réglage « Bloquer HTTP non chiffré vers les noms de serveur et les adresses publiques » est activé, et les formes d\'adresse ambiguës sont refusées même quand il est désactivé.';

  @override
  String get syncErrorAuthTimeout =>
      'Délai dépassé lors de la connexion au serveur';

  @override
  String get syncErrorAuth => 'Erreur lors de l\'authentification';

  @override
  String get syncErrorInvalidCredentials => 'Identifiants invalides';

  @override
  String get syncErrorAccountBlocked =>
      'Compte bloqué par l\'administrateur. Contactez l\'assistance.';

  @override
  String get syncErrorTooManyAttempts =>
      'Trop de tentatives de connexion. Patientez quelques minutes et réessayez.';

  @override
  String get syncErrorRefreshTimeout =>
      'Délai dépassé lors du renouvellement de la session';

  @override
  String get syncErrorRefreshFailed => 'Impossible de renouveler la session';

  @override
  String get syncErrorSettingsDownload =>
      'Impossible de télécharger les paramètres distants';

  @override
  String get syncErrorSettingsUpdate =>
      'Impossible de mettre à jour les paramètres utilisateur';

  @override
  String get syncErrorSessionExpired => 'Session expirée ou non autorisée';

  @override
  String get syncErrorForbidden => 'Accès refusé par le serveur';

  @override
  String get syncErrorRateLimited =>
      'Synchronisation temporairement limitée. Réessayez bientôt.';

  @override
  String get syncErrorServerBusy =>
      'Serveur temporairement occupé, veuillez réessayer bientôt';

  @override
  String syncErrorRejected(int count) {
    return 'Synchronisation refusée par le serveur ($count éléments invalides)';
  }

  @override
  String get syncErrorSyncFailed => 'Erreur lors de la synchronisation';

  @override
  String get syncErrorOrderingReset =>
      'Impossible de supprimer les données de positionnement';

  @override
  String get fillRequiredFields =>
      'Veuillez remplir tous les champs obligatoires';

  @override
  String get licenseGpl => 'Licence GPL 3.0';

  @override
  String get openSourceTech => 'Bibliothèques Open Source & Technologies :';

  @override
  String get creditFlutter =>
      'SDK Flutter et Dart, flutter_localizations, intl et path';

  @override
  String get creditDrift => 'Base SQLite locale sqflite + sqflite_common_ffi';

  @override
  String get creditSecureStorage =>
      'flutter_secure_storage sur Keystore/Keychain pour les jetons JWT';

  @override
  String get creditRiverpod =>
      'flutter_riverpod pour l\'état réactif et l\'injection de dépendances';

  @override
  String get creditMarkdown =>
      'flutter_md et flutter_math_fork pour Markdown, GFM et formules';

  @override
  String get creditStorage =>
      'shared_preferences et path_provider pour préférences et fichiers locaux';

  @override
  String get creditFonts =>
      'Inter et JetBrains Mono integres (SIL OFL) pour la typographie';

  @override
  String get creditSyncArchive =>
      'http, archive et file_picker pour API REST, ZIP et fichiers';

  @override
  String get creditUtility =>
      'uuid et url_launcher pour identifiants et liens externes';

  @override
  String get replayTutorial => 'Revoir le Tutoriel Initial';

  @override
  String get githubRepo => 'Dépôt GitHub';

  @override
  String get searchInNote => 'Rechercher dans la note...';

  @override
  String get previousMatch => 'Correspondance précédente';

  @override
  String get nextMatch => 'Correspondance suivante';

  @override
  String get closeSearch => 'Fermer la recherche';

  @override
  String get noMatchesFound => 'Aucun résultat';

  @override
  String get back => 'Retour';

  @override
  String get readingEmptyTitle => 'Rien à lire pour l\'instant';

  @override
  String get readingEmptyHint =>
      'Cette note est vide. Passez en Modification pour commencer à écrire.';

  @override
  String get readingEmptyAction => 'Modifier la note';

  @override
  String get readingOutline => 'Sommaire';

  @override
  String get readingBackToTop => 'Retour en haut';

  @override
  String get texSyntaxError => 'Erreur de syntaxe TeX';

  @override
  String get copyLatex => 'Copier le LaTeX';

  @override
  String get latexCopied => 'LaTeX copié';

  @override
  String updatedOn(String date) {
    return 'Modifiée le $date';
  }

  @override
  String noteStats(int words, int minutes) {
    return '$words mots · $minutes min';
  }
}
