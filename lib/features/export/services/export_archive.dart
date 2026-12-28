import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' show sha256;

import '../../folders/models/folder_node.dart';
import '../../../core/services/backup_manifest.dart';

// Costruzione pura (nessuna UI, nessun I/O) degli archivi ZIP di esportazione.
//
// Tutto ciò che attraversa il confine dell'isolate (vedi `compute` in
// `ExportService`) è fatto solo di tipi primitivi e record: niente
// `NoteModel`/`FolderNode`, niente riferimenti a oggetti Flutter. Prima
// veniva copiata nell'isolate l'INTERA collezione di note anche per
// esportare una sola cartella.

/// Dati minimi di una nota per l'archivio. Le date sono millisecondi UTC:
/// i record che attraversano `compute` devono contenere solo primitivi.
typedef ExportNote = ({
  String id,
  String title,
  String content,
  String? folderId,
  bool isFavorite,
  bool isPinned,
  int orderIndex,
  int createdAtMs,
  int updatedAtMs,
});

/// Cartella "appiattita". `parentId` è `null` per la radice dell'esportazione
/// (un backup completo ne ha più d'una, l'export di una cartella una sola).
typedef ExportFolder = ({String id, String name, String? parentId});

/// Cartelle da includere e note da scrivere. `settings` è presente solo nel
/// backup completo: un export di una singola cartella non deve sovrascrivere
/// le preferenze di chi lo importa.
typedef ZipRequest = ({
  List<ExportFolder> folders,
  List<ExportNote> notes,
  Map<String, Object?>? settings,
});

/// Dati minimi di un allegato per l'archivio. [bytes] è il contenuto del
/// blob se presente sul dispositivo, `null` se l'allegato è noto solo dai
/// metadati (sincronizzato ma mai scaricato): nel manifest viaggia comunque
/// la riga, senza voce blob nello ZIP.
typedef ExportAttachment = ({
  String id,
  String name,
  String? folderId,
  String kind,
  String mime,
  int sizeBytes,
  String sha256,
  bool isFavorite,
  bool isPinned,
  int createdAtMs,
  int updatedAtMs,
  int uploadState,
  Uint8List? bytes,
});

/// Richiesta completa con allegati. Record separato da [ZipRequest] così
/// i chiamanti esistenti (e i loro test) non cambiano forma.
typedef ZipRequestWithAttachments = ({
  ZipRequest request,
  List<ExportAttachment> attachments,
});

typedef ZipResult = ({
  Uint8List bytes,
  int noteCount,

  /// Allegati descritti nel manifest (con o senza blob).
  int attachmentCount,

  /// Voci blob effettivamente scritte (deduplicate per hash).
  int blobCount,

  /// Allegati i cui metadati viaggiano senza contenuto (file assente sul
  /// dispositivo o hash non valido): l'utente deve saperlo, non scoprirlo
  /// al ripristino.
  int missingBlobCount,

  /// Allegati il cui file era presente ma NON corrisponde a
  /// dimensione/hash dichiarati (corrotto o sostituito): esclusi dal
  /// backup e dichiarati a parte, mai scritti sotto un hash che non
  /// hanno (review-02 P2-5).
  int corruptBlobCount,

  /// Somma delle dimensioni decompresse di tutte le voci: è il numero che
  /// l'importazione confronta col suo tetto anti zip-bomb, quindi
  /// l'esportazione può dichiarare in anticipo se il backup prodotto
  /// sarebbe rifiutato in reimportazione (DATA-06).
  int uncompressedBytes,
});

/// Cartella che raccoglie le note senza cartella (o con cartella ignota)
/// nel backup completo.
///
/// È un contenitore dell'ARCHIVIO, non una cartella dell'utente:
/// l'importazione (`import_parser.dart`, che legge questa stessa costante)
/// riporta alla radice le note che stanno direttamente al suo interno. I
/// backup già prodotti conservano il nome com'era quando sono stati creati:
/// cambiarlo qui significherebbe non riconoscerli più all'importazione.
const String uncatalogedFolderName = 'Non_Catalogate';

// Caratteri illegali nei nomi di file Windows più controlli, DEL e
// caratteri di direzione Unicode (bidi override/isolate, BOM): questi
// ultimi non rompono il filesystem ma rendono il nome ingannevole a
// schermo in un archivio condiviso.
final RegExp _illegalNameChars = RegExp(
  '[\\\\/:*?"<>|\\x00-\\x1F\\x7F\\u202A-\\u202E\\u2066-\\u2069\\uFEFF]',
);

/// Nomi di dispositivo riservati Windows: un file chiamato `CON.md` o una
/// cartella `aux` rendono lo ZIP non estraibile correttamente su Windows
/// (DATA-23). Il confronto è sul nome senza estensione, case-insensitive.
const Set<String> _windowsReservedNames = {
  'con',
  'prn',
  'aux',
  'nul',
  'com1',
  'com2',
  'com3',
  'com4',
  'com5',
  'com6',
  'com7',
  'com8',
  'com9',
  'lpt1',
  'lpt2',
  'lpt3',
  'lpt4',
  'lpt5',
  'lpt6',
  'lpt7',
  'lpt8',
  'lpt9',
};

/// Tetto in byte UTF-8 per un singolo segmento di percorso. Il limite dei
/// filesystem è 255 byte; 200 lascia spazio al suffisso di collisione
/// ` (2)` e all'estensione `.md` senza superare il limite.
const int maxPathSegmentBytes = 200;

/// Tronca [value] a [maxBytes] byte UTF-8 senza spezzare un carattere.
String truncateUtf8Bytes(String value, int maxBytes) {
  if (utf8.encode(value).length <= maxBytes) return value;
  final buffer = StringBuffer();
  var used = 0;
  for (final rune in value.runes) {
    final char = String.fromCharCode(rune);
    final length = utf8.encode(char).length;
    if (used + length > maxBytes) break;
    buffer.write(char);
    used += length;
  }
  return buffer.toString();
}

/// Rende [name] utilizzabile come nome di file su Windows, macOS e Linux:
/// caratteri illegali sostituiti, punti/spazi finali rimossi (Windows li
/// tronca in silenzio creando collisioni), nomi riservati Windows
/// disinnescati con `_`, lunghezza limitata in byte UTF-8 (DATA-23).
String sanitizeFileName(String name) {
  var sanitized = name.replaceAll(_illegalNameChars, '_').trim();
  sanitized = sanitized.replaceAll(RegExp(r'[. ]+$'), '');
  if (sanitized.isEmpty) return 'untitled';
  sanitized = truncateUtf8Bytes(sanitized, maxPathSegmentBytes);
  sanitized = sanitized.replaceAll(RegExp(r'[. ]+$'), '');
  if (sanitized.isEmpty) return 'untitled';
  final base = sanitized.split('.').first.trim().toLowerCase();
  if (_windowsReservedNames.contains(base)) sanitized = '${sanitized}_';
  return sanitized;
}

/// Come [sanitizeFileName], ma per un segmento di percorso: `.` e `..`
/// (o nomi fatti di soli punti) sono navigazione, non nomi di cartella, e in
/// uno ZIP diventerebbero una voce con path traversal.
String sanitizeFolderName(String name) {
  // Nomi fatti di soli punti/spazi (`.`, `..`, `...`): navigazione, non
  // nomi. Vanno intercettati prima di sanitizeFileName, che li ridurrebbe
  // a 'untitled' confondendoli con una cartella senza nome.
  if (name.trim().replaceAll('.', '').trim().isEmpty) return '_';
  final sanitized = sanitizeFileName(name);
  return sanitized.replaceAll('.', '').isEmpty ? '_' : sanitized;
}

/// Contenuto Markdown di una nota: se il testo non inizia già con un titolo
/// di primo livello, il titolo della nota viene anteposto.
String noteMarkdownContent(String title, String content) {
  if (!content.startsWith('# ') && title.trim().isNotEmpty) {
    return '# $title\n\n$content';
  }
  return content;
}

/// Appiattisce [roots] in pre-ordine. Le radici hanno `parentId == null`,
/// qualunque sia il loro `parentId` nel nodo: chi esporta un sottoalbero ne
/// ottiene percorsi relativi alla cartella scelta.
List<ExportFolder> flattenFolderTree(List<FolderNode> roots) {
  final result = <ExportFolder>[];
  void visit(FolderNode node, String? parentId) {
    result.add((id: node.id, name: node.name, parentId: parentId));
    for (final child in node.children) {
      visit(child, node.id);
    }
  }

  for (final root in roots) {
    visit(root, null);
  }
  return result;
}

String _shortId(String id) => id.length > 6 ? id.substring(0, 6) : id;

/// Percorso `dir/baseName.md` non ancora usato. Il confronto ignora le
/// maiuscole perché su Windows e macOS `Nota.md` e `nota.md` sono lo stesso
/// file. Collisioni → `baseName (2).md`, `baseName (3).md`, ... Il nome
/// viene ri-troncato a ogni tentativo così segmento + suffisso +
/// estensione restano entro il tetto in byte (DATA-23).
String _uniquePath(Set<String> usedLowercase, String dir, String baseName) {
  var counter = 1;
  while (true) {
    final suffix = counter == 1 ? '' : ' ($counter)';
    final fitted = truncateUtf8Bytes(
      baseName,
      maxPathSegmentBytes - utf8.encode('$suffix.md').length,
    ).replaceAll(RegExp(r'[. ]+$'), '');
    final candidate = '$dir/${fitted.isEmpty ? 'untitled' : fitted}$suffix.md';
    if (usedLowercase.add(candidate.toLowerCase())) return candidate;
    counter++;
  }
}

/// Segmento di percorso univoco tra fratelli (DATA-10).
///
/// Prima solo i file nota avevano l'unicità ` (2)`: due cartelle sorelle
/// omonime (o che sanitizzano uguale, es. `A/B` e `A:B`, o che differiscono
/// solo per maiuscole) condividevano il percorso nello ZIP e al reimport
/// si fondevano in una cartella sola. Ora ogni cartella riceve un segmento
/// deterministico univoco tra i fratelli; il nome vero resta nel manifest,
/// e l'importazione con manifest ricostruisce la gerarchia da id/parentId
/// e nome, quindi il suffisso è solo layout dell'archivio. Alla radice
/// sono riservati anche `Non_Catalogate` (contenitore delle note senza
/// cartella: una vera cartella con quel nome non deve essere scambiata per
/// il contenitore) e `attachments` (cartella dei blob).
Map<String, String> _uniqueFolderSegments(List<ExportFolder> folders) {
  final usedByParent = <String?, Set<String>>{
    null: {
      uncatalogedFolderName.toLowerCase(),
      backupAttachmentsDirName.toLowerCase(),
    },
  };
  final segments = <String, String>{};
  for (final folder in folders) {
    final used = usedByParent.putIfAbsent(folder.parentId, () => <String>{});
    final base = sanitizeFolderName(folder.name);
    var counter = 1;
    while (true) {
      final suffix = counter == 1 ? '' : ' ($counter)';
      final fitted = truncateUtf8Bytes(
        base,
        maxPathSegmentBytes - utf8.encode(suffix).length,
      ).replaceAll(RegExp(r'[. ]+$'), '');
      final candidate = '${fitted.isEmpty ? '_' : fitted}$suffix';
      if (used.add(candidate.toLowerCase())) {
        segments[folder.id] = candidate;
        break;
      }
      counter++;
    }
  }
  return segments;
}

/// Costruisce e codifica lo ZIP senza allegati. Vedi
/// [buildNotesZipWithAttachments].
ZipResult buildNotesZip(ZipRequest request) => _buildZip(request, const []);

/// Come [buildNotesZip], con gli allegati inclusi (DATA-05/UX-02): i blob
/// vanno in `attachments/<sha256>` deduplicati per contenuto e i metadati
/// nella sezione additiva `attachments` del manifest v1. Funzione
/// TOP-LEVEL perché è il requisito di `compute`.
ZipResult buildNotesZipWithAttachments(ZipRequestWithAttachments input) =>
    _buildZip(input.request, input.attachments);

/// Costruisce e codifica lo ZIP. La compressione è CPU-bound e sincrona:
/// sul thread della UI bloccherebbe l'interfaccia per tutta la durata su
/// backup voluminosi, quindi i chiamanti la eseguono con `compute`.
ZipResult _buildZip(ZipRequest request, List<ExportAttachment> attachments) {
  final folderById = <String, ExportFolder>{
    for (final folder in request.folders) folder.id: folder,
  };
  final segmentById = _uniqueFolderSegments(request.folders);

  final pathCache = <String, String>{};
  String? resolveFolderPath(String folderId) {
    final cached = pathCache[folderId];
    if (cached != null) return cached;

    // Risale da [folderId] alla radice. `seen` rende la risalita sicura anche
    // con riferimenti `parentId` ciclici in dati corrotti.
    final segments = <String>[];
    final seen = <String>{};
    String? current = folderId;
    while (current != null && seen.add(current)) {
      final segment = segmentById[current];
      if (segment == null) break;
      segments.add(segment);
      current = folderById[current]?.parentId;
    }
    if (segments.isEmpty) return null;

    final path = segments.reversed.join('/');
    pathCache[folderId] = path;
    return path;
  }

  final archive = Archive();
  final usedPaths = <String>{};
  final manifestFolders = <BackupFolder>[];
  final manifestNotes = <BackupNote>[];
  var noteCount = 0;
  var uncompressedBytes = 0;

  // Il percorso è calcolato una volta anche per il manifest: se il Markdown
  // viene rinominato per una collisione (`Nota (2).md`), il manifest deve
  // puntare allo stesso file, non al nome "ideale".
  for (final folder in request.folders) {
    final path = resolveFolderPath(folder.id);
    if (path == null) continue;
    manifestFolders.add(
      BackupFolder(
        id: folder.id,
        name: folder.name,
        parentId: folder.parentId,
        path: path,
      ),
    );
  }

  for (final note in request.notes) {
    final folderId = note.folderId;
    final dir =
        (folderId == null ? null : resolveFolderPath(folderId)) ??
        uncatalogedFolderName;
    final baseName = sanitizeFileName(
      note.title.trim().isEmpty ? 'Nota_${_shortId(note.id)}' : note.title,
    );
    final path = _uniquePath(usedPaths, dir, baseName);

    final bytes = utf8.encode(noteMarkdownContent(note.title, note.content));
    archive.addFile(ArchiveFile(path, bytes.length, bytes));
    uncompressedBytes += bytes.length;
    manifestNotes.add(
      BackupNote(
        path: path,
        id: note.id,
        title: note.title,
        content: note.content,
        folderId: note.folderId,
        isFavorite: note.isFavorite,
        isPinned: note.isPinned,
        orderIndex: note.orderIndex,
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          note.createdAtMs,
          isUtc: true,
        ),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(
          note.updatedAtMs,
          isUtc: true,
        ),
      ),
    );
    noteCount++;
  }

  // Allegati: un blob per contenuto distinto (dedupe per hash). Un hash
  // non in forma canonica non può diventare un percorso: quell'allegato
  // viaggia solo come metadati e viene contato tra i mancanti, così il
  // messaggio finale lo dichiara invece di perdere il file in silenzio.
  //
  // P2-5: prima di dichiarare un blob «incluso» se ne verifica lo
  // SHA-256, non solo la lunghezza: un file corrotto/sostituito a parità
  // di dimensione verrebbe altrimenti scritto come `attachments/<sha>`
  // con contenuto che non ha quell'hash, e l'import lo rifiuterebbe al
  // ripristino. La verifica è una per hash distinto; se più righe
  // condividono l'hash basta che una copia dei byte lo verifichi.
  final verifiedBlobBySha = <String, Uint8List>{};
  for (final attachment in attachments) {
    final bytes = attachment.bytes;
    if (bytes == null ||
        !isBackupSha256(attachment.sha256) ||
        bytes.length != attachment.sizeBytes ||
        verifiedBlobBySha.containsKey(attachment.sha256)) {
      continue;
    }
    if (sha256.convert(bytes).toString() == attachment.sha256) {
      verifiedBlobBySha[attachment.sha256] = bytes;
    }
  }

  final manifestAttachments = <BackupAttachment>[];
  final writtenBlobs = <String>{};
  var missingBlobCount = 0;
  var corruptBlobCount = 0;
  for (final attachment in attachments) {
    final verifiedBytes = verifiedBlobBySha[attachment.sha256];
    final canWriteBlob =
        verifiedBytes != null &&
        verifiedBytes.length == attachment.sizeBytes;
    String? blobPath;
    if (canWriteBlob) {
      blobPath = backupAttachmentBlobPath(attachment.sha256);
      if (writtenBlobs.add(attachment.sha256)) {
        archive.addFile(
          ArchiveFile(blobPath, verifiedBytes.length, verifiedBytes),
        );
        uncompressedBytes += verifiedBytes.length;
      }
    } else if (attachment.bytes != null) {
      // File presente ma dimensione/hash non corrispondono: corrotto,
      // dichiarato come tale invece che come «non presente».
      corruptBlobCount++;
    } else {
      missingBlobCount++;
    }
    manifestAttachments.add(
      BackupAttachment(
        id: attachment.id,
        name: attachment.name,
        folderId: attachment.folderId,
        kind: attachment.kind,
        mime: attachment.mime,
        sizeBytes: attachment.sizeBytes,
        sha256: attachment.sha256,
        isFavorite: attachment.isFavorite,
        isPinned: attachment.isPinned,
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          attachment.createdAtMs,
          isUtc: true,
        ),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(
          attachment.updatedAtMs,
          isUtc: true,
        ),
        uploadState: attachment.uploadState,
        blobPath: blobPath,
      ),
    );
  }

  // Il manifest è l'ultima voce: se un giorno un Markdown dovesse chiamarsi
  // come lui (impossibile col sanitize attuale, che appende `.md`), il file
  // dei metadati resterebbe comunque quello canonico.
  final manifest = BackupManifest(
    folders: manifestFolders,
    notes: manifestNotes,
    attachments: manifestAttachments,
    settings: request.settings,
  );
  final manifestBytes = utf8.encode(manifest.encode());
  archive.addFile(
    ArchiveFile(backupManifestFileName, manifestBytes.length, manifestBytes),
  );
  uncompressedBytes += manifestBytes.length;

  final encoded = ZipEncoder().encode(archive);
  return (
    bytes: Uint8List.fromList(encoded),
    noteCount: noteCount,
    attachmentCount: manifestAttachments.length,
    blobCount: writtenBlobs.length,
    missingBlobCount: missingBlobCount,
    corruptBlobCount: corruptBlobCount,
    uncompressedBytes: uncompressedBytes,
  );
}
