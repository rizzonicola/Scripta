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
  String get deleteFolderConfirmation =>
      'Voulez-vous vraiment supprimer ce dossier et ses sous-dossiers ?';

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
  String get modeReadOnly => 'Mode Lecture Seule';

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
  String get accountServerSection => 'COMPTE & SERVEUR BACKEND';

  @override
  String get syncTogglesSection => 'DÉCLENCHEURS DE SYNCHRONISATION';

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
  String get syncOnAppLifecycle =>
      'À la fermeture / arrière-plan (Cycle de vie)';

  @override
  String get syncOnAppLifecycleDesc =>
      'Envoyer les modifications lorsque l\'application est en pause ou fermée';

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
      'Ce serveur est joint en http:// sur votre réseau local ou votre VPN : votre mot de passe, votre jeton d\'accès et vos notes circulent sans chiffrement et peuvent être lus par toute personne sur le même réseau. Ne continuez que sur un réseau de confiance.';

  @override
  String get lanHttpConfirmAction => 'Se connecter quand même';

  @override
  String get disconnect => 'Déconnexion';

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
    return 'La connexion avec un autre compte ou serveur supprimera de cet appareil $notes notes, $folders dossiers et $attachments pièces jointes. $unsynced modifications non synchronisées seraient perdues définitivement. Annulez pour tout conserver en l\'état.';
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
    return 'Le serveur déclare une archive bien plus petite que celle de cet appareil. L\'appliquer supprimerait $notes notes, $folders dossiers et $attachments pièces jointes de cet appareil. La synchronisation est suspendue et les données locales sont conservées jusqu\'à votre décision.';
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
  String get syncErrorInvalidResponse =>
      'Réponse du serveur invalide (JSON malformé)';

  @override
  String get syncErrorInvalidResponseShort => 'Réponse du serveur invalide';

  @override
  String get syncErrorUrlScheme =>
      'URL du serveur invalide : utilisez https:// (ou http:// sur un réseau local privé)';

  @override
  String get syncErrorUrlComponents =>
      'URL du serveur invalide : n\'incluez pas d\'identifiants, de paramètres de requête ni de fragment';

  @override
  String get syncErrorUrlInsecure =>
      'URL non sécurisée : utilisez https:// (http n\'est autorisé que pour localhost ou un réseau local privé)';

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
