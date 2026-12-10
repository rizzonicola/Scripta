import 'package:flutter/widgets.dart';

/// Stringhe (it/en/fr) di allegati e lista note. Come [DesktopStrings], sono
/// scritte a mano e non negli .arb per non richiedere `flutter gen-l10n`;
/// le lingue non presenti ripiegano sull'inglese.
class AttachmentStrings {
  final String _lang;
  const AttachmentStrings._(this._lang);

  factory AttachmentStrings.of(BuildContext context) {
    final code = Localizations.localeOf(context).languageCode;
    return AttachmentStrings._(_table.containsKey(code) ? code : 'en');
  }

  String _t(String key) => _table[_lang]![key] ?? _table['en']![key] ?? key;

  // Azioni
  String get addFile => _t('addFile');
  String get open => _t('open');
  String get saveCopy => _t('saveCopy');
  String get rename => _t('rename');
  String get moveToFolder => _t('moveToFolder');
  String get pin => _t('pin');
  String get unpin => _t('unpin');
  String get favorite => _t('favorite');
  String get unfavorite => _t('unfavorite');
  String get delete => _t('delete');
  String get deleteTitle => _t('deleteTitle');
  String get cancel => _t('cancel');
  String get retry => _t('retry');
  String get retryUpload => _t('retryUpload');
  String get save => _t('save');
  String get renameTitle => _t('renameTitle');
  String get renameHint => _t('renameHint');
  String get renameInvalid => _t('renameInvalid');
  String get info => _t('info');
  String get close => _t('close');

  // Stati
  String get downloading => _t('downloading');
  String get uploadPending => _t('uploadPending');
  String get notDownloaded => _t('notDownloaded');
  String get offline => _t('offline');
  String get missingOnServer => _t('missingOnServer');
  String get corrupted => _t('corrupted');
  String get uploadRejected => _t('uploadRejected');
  String get notAvailableYet => _t('notAvailableYet');
  String get quotaExceeded => _t('quotaExceeded');
  String get serverTooOld => _t('serverTooOld');
  String get unsupportedFormat => _t('unsupportedFormat');
  String get cannotOpenPdf => _t('cannotOpenPdf');
  String get cannotOpenImage => _t('cannotOpenImage');
  String get fileMissing => _t('fileMissing');
  String get genericError => _t('genericError');

  // Tipi e informazioni
  String get kindPdf => _t('kindPdf');
  String get kindImage => _t('kindImage');
  String get infoName => _t('infoName');
  String get infoType => _t('infoType');
  String get infoSize => _t('infoSize');
  String get infoCreated => _t('infoCreated');
  String get infoUpdated => _t('infoUpdated');

  // Impostazioni
  String get settingsSection => _t('settingsSection');
  String get autoDownloadTitle => _t('autoDownloadTitle');
  String get autoDownloadNever => _t('autoDownloadNever');
  String get autoDownloadSmall => _t('autoDownloadSmall');
  String get autoDownloadAlways => _t('autoDownloadAlways');
  String get autoDownloadHint => _t('autoDownloadHint');

  String deleteMessage(String name) =>
      _t('deleteMessage').replaceAll('{name}', name);

  String semanticsLabel(String kind, String name) =>
      _t('semantics').replaceAll('{kind}', kind).replaceAll('{name}', name);

  /// "PDF · 2,3 MB" / "Immagine · 840 KB".
  String subtitle(String kind, String size) => '$kind · $size';

  String filesCount(int n) =>
      _t(n == 1 ? 'filesCountOne' : 'filesCountMany').replaceAll('{n}', '$n');

  String notesCount(int n) =>
      _t(n == 1 ? 'notesCountOne' : 'notesCountMany').replaceAll('{n}', '$n');

  String get reorderHint => _t('reorderHint');

  String pageOf(int page, int total) => _t(
    'pageOf',
  ).replaceAll('{page}', '$page').replaceAll('{total}', '$total');

  String tooLarge(String maxLabel) =>
      _t('tooLarge').replaceAll('{max}', maxLabel);

  String addedCount(int n) =>
      _t(n == 1 ? 'addedOne' : 'addedMany').replaceAll('{n}', '$n');

  String unsupportedCount(int n) =>
      _t(n == 1 ? 'unsupportedOne' : 'unsupportedMany').replaceAll('{n}', '$n');

  String get goToPage => _t('goToPage');
  String get moveRootLabel => _t('moveRootLabel');
  String get moveNoFolders => _t('moveNoFolders');
  String get pageNumberHint => _t('pageNumberHint');
  String get largeFileWarning => _t('largeFileWarning');
  String get savedCopy => _t('savedCopy');
  String get saveFailed => _t('saveFailed');

  /// Dimensione leggibile (B / KB / MB / GB) con la virgola o il punto in
  /// base alla lingua.
  String formatSize(int bytes) {
    String fmt(double v) {
      final s = v >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
      final clean = s.endsWith('.0') ? s.substring(0, s.length - 2) : s;
      return _lang == 'en' ? clean : clean.replaceAll('.', ',');
    }

    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${fmt(bytes / 1024)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${fmt(bytes / (1024 * 1024))} MB';
    return '${fmt(bytes / (1024 * 1024 * 1024))} GB';
  }

  static const Map<String, Map<String, String>> _table = {
    'it': {
      'addFile': 'Aggiungi file',
      'open': 'Apri',
      'saveCopy': 'Salva una copia',
      'rename': 'Rinomina',
      'moveToFolder': 'Sposta in cartella',
      'pin': 'Fissa',
      'unpin': 'Rimuovi da fissati',
      'favorite': 'Aggiungi ai preferiti',
      'unfavorite': 'Rimuovi dai preferiti',
      'delete': 'Elimina',
      'deleteTitle': 'Eliminare l’allegato?',
      'deleteMessage': '“{name}” verrà eliminato su tutti i tuoi dispositivi.',
      'cancel': 'Annulla',
      'retry': 'Riprova',
      'retryUpload': 'Riprova caricamento',
      'save': 'Salva',
      'renameTitle': 'Rinomina allegato',
      'renameHint': 'Nome del file',
      'renameInvalid': 'Il nome non può essere vuoto né superare 255 caratteri.',
      'info': 'Informazioni file',
      'close': 'Chiudi',
      'downloading': 'Scaricamento…',
      'uploadPending': 'Caricamento in attesa',
      'notDownloaded': 'Non ancora scaricato',
      'offline': 'Nessuna connessione',
      'missingOnServer': 'File non trovato sul server',
      'corrupted': 'File danneggiato, riprova',
      'uploadRejected': 'Caricamento non riuscito',
      'notAvailableYet': 'Il file non è ancora disponibile su questo dispositivo.',
      'quotaExceeded': 'Spazio sul server esaurito',
      'serverTooOld': 'Server non aggiornato: allegati non disponibili',
      'unsupportedFormat': 'Formato non supportato',
      'cannotOpenPdf': 'Impossibile aprire il PDF',
      'cannotOpenImage': 'Impossibile aprire l’immagine',
      'fileMissing': 'File non trovato su questo dispositivo',
      'genericError': 'Si è verificato un errore',
      'kindPdf': 'PDF',
      'kindImage': 'Immagine',
      'semantics': 'Allegato {kind}: {name}',
      'infoName': 'Nome',
      'infoType': 'Tipo',
      'infoSize': 'Dimensione',
      'infoCreated': 'Creato',
      'infoUpdated': 'Modificato',
      'settingsSection': 'Allegati',
      'autoDownloadTitle': 'Scarica automaticamente',
      'autoDownloadNever': 'Mai',
      'autoDownloadSmall': 'Solo file piccoli (fino a 5 MB)',
      'autoDownloadAlways': 'Sempre',
      'autoDownloadHint':
          'Se non vengono scaricati in automatico, i file si scaricano al primo tocco.',
      'filesCountOne': '{n} file',
      'filesCountMany': '{n} file',
      'notesCountOne': '{n} nota',
      'notesCountMany': '{n} note',
      'reorderHint': 'Tieni premuto e trascina per riordinare',
      'pageOf': 'Pagina {page} di {total}',
      'goToPage': 'Vai alla pagina',
      'pageNumberHint': 'Numero di pagina',
      'moveRootLabel': 'Nessuna cartella (Tutti gli elementi)',
      'moveNoFolders': 'Nessuna cartella creata',
      'tooLarge': 'File troppo grande (max {max})',
      'addedOne': '{n} file aggiunto',
      'addedMany': '{n} file aggiunti',
      'unsupportedOne': '{n} file non supportato',
      'unsupportedMany': '{n} file non supportati',
      'largeFileWarning':
          'File molto grande: il salvataggio potrebbe richiedere memoria e tempo.',
      'savedCopy': 'Copia salvata',
      'saveFailed': 'Impossibile salvare la copia',
    },
    'en': {
      'addFile': 'Add file',
      'open': 'Open',
      'saveCopy': 'Save a copy',
      'rename': 'Rename',
      'moveToFolder': 'Move to folder',
      'pin': 'Pin',
      'unpin': 'Unpin',
      'favorite': 'Add to favorites',
      'unfavorite': 'Remove from favorites',
      'delete': 'Delete',
      'deleteTitle': 'Delete attachment?',
      'deleteMessage': '“{name}” will be deleted on all your devices.',
      'cancel': 'Cancel',
      'retry': 'Retry',
      'retryUpload': 'Retry upload',
      'save': 'Save',
      'renameTitle': 'Rename attachment',
      'renameHint': 'File name',
      'renameInvalid': 'The name cannot be empty or longer than 255 characters.',
      'info': 'File information',
      'close': 'Close',
      'downloading': 'Downloading…',
      'uploadPending': 'Upload pending',
      'notDownloaded': 'Not downloaded yet',
      'offline': 'No connection',
      'missingOnServer': 'File not found on the server',
      'corrupted': 'File is damaged, try again',
      'uploadRejected': 'Upload failed',
      'notAvailableYet': 'The file is not available on this device yet.',
      'quotaExceeded': 'Server storage is full',
      'serverTooOld': 'Server not updated: attachments unavailable',
      'unsupportedFormat': 'Unsupported format',
      'cannotOpenPdf': 'Unable to open the PDF',
      'cannotOpenImage': 'Unable to open the image',
      'fileMissing': 'File not found on this device',
      'genericError': 'Something went wrong',
      'kindPdf': 'PDF',
      'kindImage': 'Image',
      'semantics': '{kind} attachment: {name}',
      'infoName': 'Name',
      'infoType': 'Type',
      'infoSize': 'Size',
      'infoCreated': 'Created',
      'infoUpdated': 'Modified',
      'settingsSection': 'Attachments',
      'autoDownloadTitle': 'Download automatically',
      'autoDownloadNever': 'Never',
      'autoDownloadSmall': 'Small files only (up to 5 MB)',
      'autoDownloadAlways': 'Always',
      'autoDownloadHint':
          'Files that are not downloaded automatically are downloaded on first tap.',
      'filesCountOne': '{n} file',
      'filesCountMany': '{n} files',
      'notesCountOne': '{n} note',
      'notesCountMany': '{n} notes',
      'reorderHint': 'Press and hold, then drag to reorder',
      'pageOf': 'Page {page} of {total}',
      'goToPage': 'Go to page',
      'pageNumberHint': 'Page number',
      'moveRootLabel': 'No folder (All items)',
      'moveNoFolders': 'No folders created',
      'tooLarge': 'File too large (max {max})',
      'addedOne': '{n} file added',
      'addedMany': '{n} files added',
      'unsupportedOne': '{n} unsupported file',
      'unsupportedMany': '{n} unsupported files',
      'largeFileWarning':
          'Very large file: saving may need a lot of memory and time.',
      'savedCopy': 'Copy saved',
      'saveFailed': 'Unable to save the copy',
    },
    'fr': {
      'addFile': 'Ajouter un fichier',
      'open': 'Ouvrir',
      'saveCopy': 'Enregistrer une copie',
      'rename': 'Renommer',
      'moveToFolder': 'Déplacer vers un dossier',
      'pin': 'Épingler',
      'unpin': 'Désépingler',
      'favorite': 'Ajouter aux favoris',
      'unfavorite': 'Retirer des favoris',
      'delete': 'Supprimer',
      'deleteTitle': 'Supprimer la pièce jointe ?',
      'deleteMessage':
          '« {name} » sera supprimé sur tous vos appareils.',
      'cancel': 'Annuler',
      'retry': 'Réessayer',
      'retryUpload': 'Relancer l’envoi',
      'save': 'Enregistrer',
      'renameTitle': 'Renommer la pièce jointe',
      'renameHint': 'Nom du fichier',
      'renameInvalid':
          'Le nom ne peut pas être vide ni dépasser 255 caractères.',
      'info': 'Informations sur le fichier',
      'close': 'Fermer',
      'downloading': 'Téléchargement…',
      'uploadPending': 'Envoi en attente',
      'notDownloaded': 'Pas encore téléchargé',
      'offline': 'Pas de connexion',
      'missingOnServer': 'Fichier introuvable sur le serveur',
      'corrupted': 'Fichier endommagé, réessayez',
      'uploadRejected': 'Échec de l’envoi',
      'notAvailableYet':
          'Le fichier n’est pas encore disponible sur cet appareil.',
      'quotaExceeded': 'Espace du serveur épuisé',
      'serverTooOld': 'Serveur non mis à jour : pièces jointes indisponibles',
      'unsupportedFormat': 'Format non pris en charge',
      'cannotOpenPdf': 'Impossible d’ouvrir le PDF',
      'cannotOpenImage': 'Impossible d’ouvrir l’image',
      'fileMissing': 'Fichier introuvable sur cet appareil',
      'genericError': 'Une erreur s’est produite',
      'kindPdf': 'PDF',
      'kindImage': 'Image',
      'semantics': 'Pièce jointe {kind} : {name}',
      'infoName': 'Nom',
      'infoType': 'Type',
      'infoSize': 'Taille',
      'infoCreated': 'Créé',
      'infoUpdated': 'Modifié',
      'settingsSection': 'Pièces jointes',
      'autoDownloadTitle': 'Télécharger automatiquement',
      'autoDownloadNever': 'Jamais',
      'autoDownloadSmall': 'Petits fichiers uniquement (jusqu’à 5 Mo)',
      'autoDownloadAlways': 'Toujours',
      'autoDownloadHint':
          'Les fichiers non téléchargés automatiquement le sont au premier appui.',
      'filesCountOne': '{n} fichier',
      'filesCountMany': '{n} fichiers',
      'notesCountOne': '{n} note',
      'notesCountMany': '{n} notes',
      'reorderHint': 'Maintenir enfoncé, puis faire glisser pour réordonner',
      'pageOf': 'Page {page} sur {total}',
      'goToPage': 'Aller à la page',
      'pageNumberHint': 'Numéro de page',
      'moveRootLabel': 'Aucun dossier (Tous les éléments)',
      'moveNoFolders': 'Aucun dossier créé',
      'tooLarge': 'Fichier trop volumineux (max {max})',
      'addedOne': '{n} fichier ajouté',
      'addedMany': '{n} fichiers ajoutés',
      'unsupportedOne': '{n} fichier non pris en charge',
      'unsupportedMany': '{n} fichiers non pris en charge',
      'largeFileWarning':
          'Fichier très volumineux : l’enregistrement peut demander beaucoup de mémoire et de temps.',
      'savedCopy': 'Copie enregistrée',
      'saveFailed': 'Impossible d’enregistrer la copie',
    },
  };
}
