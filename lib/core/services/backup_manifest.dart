import 'dart:convert';

/// Nome del file di metadati scritto alla radice di ogni backup Scripta.
const String backupManifestFileName = 'scripta-backup.json';
const String backupManifestFormat = 'scripta-backup';

/// Versione del formato. Resta 1 anche con gli allegati (DATA-05): la
/// sezione `attachments` è ADDITIVA e opzionale. Un backup nuovo letto da
/// una versione vecchia importa note/cartelle/impostazioni e ignora la
/// chiave sconosciuta e le voci `attachments/<sha256>` (non sono Markdown);
/// un backup vecchio letto da questa versione ha semplicemente zero
/// allegati. Alzare la versione romperebbe la prima direzione senza motivo.
const int backupManifestVersion = 1;

/// Cartella dell'archivio che contiene i blob degli allegati, un file per
/// contenuto distinto, nominato con lo SHA-256 esadecimale minuscolo del
/// contenuto stesso: `attachments/<sha256>`. Il nome è derivato dal
/// contenuto, mai dal nome scelto dall'utente, quindi non è un vettore di
/// path traversal e due allegati con lo stesso contenuto condividono un
/// solo blob (dedupe).
const String backupAttachmentsDirName = 'attachments';

/// Percorso ZIP del blob di un allegato con hash [sha256].
String backupAttachmentBlobPath(String sha256) =>
    '$backupAttachmentsDirName/$sha256';

final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

/// `true` se [value] è uno SHA-256 esadecimale minuscolo: l'unica forma
/// ammessa in un percorso di blob o in un riferimento del manifest.
bool isBackupSha256(String value) => _sha256Pattern.hasMatch(value);

/// Metadati di una nota nel manifest. `path` è il percorso della voce ZIP
/// (con `/`) e serve a collegare il manifest al file Markdown corrispondente.
class BackupNote {
  final String path;
  final String id;
  final String title;
  final String content;
  final String? folderId;
  final bool isFavorite;
  final bool isPinned;
  final int orderIndex;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  const BackupNote({
    required this.path,
    required this.id,
    required this.title,
    required this.content,
    required this.folderId,
    required this.isFavorite,
    required this.isPinned,
    required this.orderIndex,
    required this.createdAt,
    required this.updatedAt,
  });

  Map<String, Object?> toJson() => {
    'path': path,
    'id': id,
    'title': title,
    'content': content,
    'folderId': folderId,
    'isFavorite': isFavorite,
    'isPinned': isPinned,
    'orderIndex': orderIndex,
    'createdAt': createdAt?.toUtc().toIso8601String(),
    'updatedAt': updatedAt?.toUtc().toIso8601String(),
  };

  factory BackupNote.fromJson(Map<String, dynamic> json) {
    final path = json['path'];
    if (path is! String || path.trim().isEmpty) {
      throw const FormatException('Manifest: nota senza path');
    }
    // Cast difensivi: un manifest ostile con tipi sbagliati deve produrre
    // un FormatException chiaro, non un TypeError generico.
    String str(String key) {
      final v = json[key];
      if (v == null) return '';
      if (v is! String) {
        throw FormatException('Manifest: campo $key non valido');
      }
      return v;
    }

    final folderId = json['folderId'];
    if (folderId != null && folderId is! String) {
      throw const FormatException('Manifest: campo folderId non valido');
    }
    return BackupNote(
      path: path,
      id: str('id'),
      title: str('title'),
      content: str('content'),
      folderId: folderId as String?,
      isFavorite: json['isFavorite'] == true,
      isPinned: json['isPinned'] == true,
      orderIndex: (json['orderIndex'] as num?)?.toInt() ?? 0,
      createdAt: _parseDate(json['createdAt']),
      updatedAt: _parseDate(json['updatedAt']),
    );
  }
}

/// Cartella del backup, incluse quelle vuote (che non hanno file Markdown e
/// quindi andrebbero perse senza manifest). `path` è relativo alla radice
/// dell'archivio e non include la cartella contenitore `Non_Catalogate`.
class BackupFolder {
  final String id;
  final String name;
  final String? parentId;
  final String path;

  const BackupFolder({
    required this.id,
    required this.name,
    required this.parentId,
    required this.path,
  });

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'parentId': parentId,
    'path': path,
  };

  factory BackupFolder.fromJson(Map<String, dynamic> json) {
    final path = json['path'];
    if (path is! String || path.trim().isEmpty) {
      throw const FormatException('Manifest: cartella senza path');
    }
    String str(String key) {
      final v = json[key];
      if (v == null) return '';
      if (v is! String) {
        throw FormatException('Manifest: campo $key non valido');
      }
      return v;
    }

    final parentId = json['parentId'];
    if (parentId != null && parentId is! String) {
      throw const FormatException('Manifest: campo parentId non valido');
    }
    return BackupFolder(
      id: str('id'),
      name: str('name'),
      parentId: parentId as String?,
      path: path,
    );
  }
}

/// Metadati di un allegato nel manifest (sezione additiva, DATA-05).
///
/// [blobPath] è il percorso del contenuto nello ZIP
/// (`attachments/<sha256>`) oppure `null` se al momento dell'esportazione
/// il file non era presente sul dispositivo (allegato sincronizzato ma mai
/// scaricato): in quel caso viaggiano solo i metadati. [uploadState] usa
/// gli stessi valori del DB: 0 = sul server, 1 = da caricare, 2 =
/// rifiutato/non verificato. Attenzione: 0 è solo ciò che il backup
/// DICHIARA — il manifest non registra server/account di provenienza,
/// quindi l'importazione non lo tratta come conferma su questo account
/// (review-02 P2-4).
class BackupAttachment {
  final String id;
  final String name;
  final String? folderId;
  final String kind; // 'pdf' | 'image'
  final String mime;
  final int sizeBytes;
  final String sha256;
  final bool isFavorite;
  final bool isPinned;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final int uploadState;
  final String? blobPath;

  const BackupAttachment({
    required this.id,
    required this.name,
    required this.folderId,
    required this.kind,
    required this.mime,
    required this.sizeBytes,
    required this.sha256,
    required this.isFavorite,
    required this.isPinned,
    required this.createdAt,
    required this.updatedAt,
    required this.uploadState,
    required this.blobPath,
  });

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'folderId': folderId,
    'kind': kind,
    'mime': mime,
    'sizeBytes': sizeBytes,
    'sha256': sha256,
    'isFavorite': isFavorite,
    'isPinned': isPinned,
    'createdAt': createdAt?.toUtc().toIso8601String(),
    'updatedAt': updatedAt?.toUtc().toIso8601String(),
    'uploadState': uploadState,
    'blobPath': blobPath,
  };

  /// Parsing VALIDANTE di una voce allegato: `null` se la voce non è
  /// utilizzabile. A differenza di note/cartelle (dove una voce malformata
  /// invalida il manifest), un singolo allegato malformato non deve far
  /// fallire il ripristino di tutte le note: il chiamante conta gli scarti
  /// e li riporta all'utente (esito onesto per elemento, DATA-08).
  ///
  /// Ogni campo è controllato contro un'allowlist: hash in forma canonica,
  /// kind/mime coerenti tra loro e con i formati supportati, dimensione
  /// entro [BackupManifest.maxAttachmentBytes], nome senza separatori né
  /// caratteri di controllo, `blobPath` esattamente il percorso derivato
  /// dall'hash (mai un percorso arbitrario scelto dal manifest).
  static BackupAttachment? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final json = Map<String, dynamic>.from(raw);

    final sha = json['sha256'];
    if (sha is! String || !isBackupSha256(sha)) return null;

    final kind = json['kind'];
    final mime = json['mime'];
    if (kind is! String || mime is! String) return null;
    const allowedMimesByKind = <String, Set<String>>{
      'pdf': {'application/pdf'},
      'image': {'image/jpeg', 'image/png', 'image/webp', 'image/gif'},
    };
    if (!(allowedMimesByKind[kind]?.contains(mime) ?? false)) return null;

    final size = json['sizeBytes'];
    if (size is! num ||
        size.toInt() != size ||
        size <= 0 ||
        size > BackupManifest.maxAttachmentBytes) {
      return null;
    }

    final rawName = json['name'];
    if (rawName is! String) return null;
    final name = rawName.trim();
    if (name.isEmpty || name.runes.length > 255) return null;
    if (name.contains('/') ||
        name.contains('\\') ||
        name.runes.any((r) => r < 0x20 || r == 0x7f)) {
      return null;
    }

    final blobPath = json['blobPath'];
    if (blobPath != null && blobPath != backupAttachmentBlobPath(sha)) {
      return null;
    }

    final uploadState = json['uploadState'];
    final folderId = json['folderId'];
    return BackupAttachment(
      id: json['id'] is String ? json['id'] as String : '',
      name: name,
      folderId: folderId is String && folderId.isNotEmpty ? folderId : null,
      kind: kind,
      mime: mime,
      sizeBytes: size.toInt(),
      sha256: sha,
      isFavorite: json['isFavorite'] == true,
      isPinned: json['isPinned'] == true,
      createdAt: _parseDate(json['createdAt']),
      updatedAt: _parseDate(json['updatedAt']),
      // Valore assente/fuori range/non intero: MAI ripiegare su 0 («sul
      // server», il valore più fiducioso); 2 = non verificato. Se il blob
      // è nello ZIP lo stato non conta e l'allegato si importa dai byte.
      uploadState:
          uploadState is num &&
              uploadState.toInt() == uploadState &&
              uploadState.toInt() >= 0 &&
              uploadState.toInt() <= 2
          ? uploadState.toInt()
          : 2,
      blobPath: blobPath as String?,
    );
  }
}

/// Manifest versionato del backup. È volutamente composto solo da tipi
/// primitivi: viene costruito e letto anche negli isolate di export/import.
class BackupManifest {
  /// Tetto sul numero di cartelle/note/allegati nel manifest. Va applicato
  /// PRIMA di costruire gli oggetti: un JSON da 200 MiB può contenere
  /// milioni di elementi minuscoli, e il limite sui byte non li conta.
  static const int maxItems = 5000;

  /// Tetto sulla dimensione di un singolo blob allegato nel backup.
  /// Allineato al fallback client per gli allegati (100 MiB): un allegato
  /// più grande non potrebbe comunque essere ricaricato sul server con la
  /// configurazione di default, e un tetto dichiarato serve sia
  /// all'importazione (anti zip-bomb per voce) sia all'esportazione, che
  /// deve poter dire in anticipo se produrrebbe un backup non
  /// reimportabile (DATA-06).
  static const int maxAttachmentBytes = 100 * 1024 * 1024;

  final int version;
  final List<BackupFolder> folders;
  final List<BackupNote> notes;

  /// Allegati del backup. Vuota nei backup prodotti prima di DATA-05 e
  /// negli export di singola cartella senza allegati.
  final List<BackupAttachment> attachments;

  /// Voci della sezione `attachments` scartate in lettura perché
  /// malformate (vedi [BackupAttachment.tryFromJson]). Sempre 0 in un
  /// manifest appena costruito per l'esportazione. L'importazione lo
  /// riporta all'utente invece di far sparire gli allegati in silenzio.
  final int skippedAttachments;

  final Map<String, Object?>? settings;

  const BackupManifest({
    this.version = backupManifestVersion,
    required this.folders,
    required this.notes,
    this.attachments = const [],
    this.skippedAttachments = 0,
    this.settings,
  });

  Map<String, Object?> toJson() => {
    'format': backupManifestFormat,
    'version': version,
    'folders': [for (final folder in folders) folder.toJson()],
    'notes': [for (final note in notes) note.toJson()],
    // Sezione additiva: omessa quando vuota, così un backup senza allegati
    // resta byte-identico al formato precedente.
    if (attachments.isNotEmpty)
      'attachments': [for (final a in attachments) a.toJson()],
    if (settings != null) 'settings': settings,
  };

  String encode() => const JsonEncoder.withIndent('  ').convert(toJson());

  factory BackupManifest.fromJson(Map<String, dynamic> json) {
    if (json['format'] != backupManifestFormat) {
      throw const FormatException('Manifest: formato non riconosciuto');
    }
    final version = (json['version'] as num?)?.toInt();
    if (version == null || version < 1) {
      throw const FormatException('Manifest: versione mancante');
    }
    if (version > backupManifestVersion) {
      throw FormatException(
        'Manifest creato da una versione più recente di Scripta '
        '(versione $version, supportata fino a $backupManifestVersion)',
      );
    }

    final rawFolders = json['folders'];
    final rawNotes = json['notes'];
    if (rawFolders is! List || rawNotes is! List) {
      throw const FormatException('Manifest: folders/notes mancanti');
    }
    // Il conteggio va fatto sui array grezzi, PRIMA di costruire gli oggetti.
    // Il vecchio controllo in ImportService arrivava dopo jsonDecode e dopo
    // BackupManifest.fromJson: la memoria era già stata allocata.
    if (rawFolders.length > maxItems || rawNotes.length > maxItems) {
      throw const FormatException('Manifest: troppi elementi');
    }
    // Elementi non-oggetto venivano scartati silenziosamente, aggirando il
    // limite sugli elementi costruiti. Il formato non li prevede: rifiutarli.
    if (rawFolders.any((item) => item is! Map) ||
        rawNotes.any((item) => item is! Map)) {
      throw const FormatException('Manifest: elemento non valido');
    }

    // Sezione allegati (additiva): assente nei backup vecchi. Se presente
    // ma non è una lista, il manifest è malformato e va rifiutato; le
    // singole voci malformate vengono invece scartate e contate, perché
    // un allegato rotto non deve impedire il ripristino delle note.
    final rawAttachments = json['attachments'];
    final attachments = <BackupAttachment>[];
    var skippedAttachments = 0;
    if (rawAttachments != null) {
      if (rawAttachments is! List) {
        throw const FormatException('Manifest: attachments non valido');
      }
      if (rawAttachments.length > maxItems) {
        throw const FormatException('Manifest: troppi elementi');
      }
      for (final item in rawAttachments) {
        final parsed = BackupAttachment.tryFromJson(item);
        if (parsed == null) {
          skippedAttachments++;
        } else {
          attachments.add(parsed);
        }
      }
    }

    final rawSettings = json['settings'];
    return BackupManifest(
      version: version,
      folders: [
        for (final item in rawFolders)
          if (item is Map)
            BackupFolder.fromJson(Map<String, dynamic>.from(item)),
      ],
      notes: [
        for (final item in rawNotes)
          if (item is Map) BackupNote.fromJson(Map<String, dynamic>.from(item)),
      ],
      attachments: attachments,
      skippedAttachments: skippedAttachments,
      settings: rawSettings is Map
          ? Map<String, Object?>.from(rawSettings)
          : null,
    );
  }

  static BackupManifest decode(String source) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(source);
    } on FormatException {
      throw const FormatException('Manifest: JSON malformato');
    }
    if (decoded is! Map) {
      throw const FormatException('Manifest: oggetto JSON atteso');
    }
    return BackupManifest.fromJson(Map<String, dynamic>.from(decoded));
  }
}

DateTime? _parseDate(Object? value) {
  if (value is String) return DateTime.tryParse(value);
  if (value is num) {
    return DateTime.fromMillisecondsSinceEpoch(value.toInt(), isUtc: true);
  }
  return null;
}
