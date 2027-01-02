import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../models/sync_models.dart';
import 'webdav_errors.dart';

/// Manifest WebDAV format 1 (design §5): stato completo della libreria,
/// scritto per ultimo via temp+MOVE. Il contenuto delle note NON è qui
/// (vive in `notes/<id>.md`); qui ci sono metadati, hash e dimensioni.
///
/// Il manifest remoto è input NON fidato (§7): [WebDavManifest.decode]
/// valida tutto prima di restituire qualsiasi cosa — ID, enum, range,
/// tetti a voci e dimensioni, riferimenti, checksum. Chi integra non
/// deve mai applicare un manifest non passato da qui.
const int kWebDavManifestFormat = 1;

/// Tetto corpo manifest: dimensionato per migliaia di note (§3), non il
/// tetto "small" di http_guard. Oltre, il download viene interrotto.
const int kWebDavManifestMaxBytes = 32 * 1024 * 1024;
const int kWebDavManifestMaxFolders = 10000;
const int kWebDavManifestMaxNotes = 50000;
const int kWebDavManifestMaxAttachments = 50000;
const int kWebDavManifestMaxDescendants = 100000;

/// Tetto nodi ESPANSI nell'ordering: un DAG condiviso localmente
/// (stessa Map/List referenziata da molti genitori) o un ciclo non
/// devono espandersi senza limite nelle traversate ricorsive/iterative.
/// Il legittimo massimo è ~70k nodi (10k cartelle + 50k id ordinati).
const int kWebDavManifestMaxOrderingNodes = 250000;

/// Tetto singolo file nota (`.md`): oltre è un errore, non una nota.
const int kWebDavNoteMaxBytes = 16 * 1024 * 1024;

/// Tetto singolo allegato dichiarato nel manifest (2 GiB).
const int kWebDavAttachmentMaxBytes = 2 * 1024 * 1024 * 1024;

/// Timestamp accettati: 1970..2100 in millis UTC. Oltre è corruzione o
/// ostilità, non clock skew (quello si gestisce a monte, §7).
const int kWebDavMaxTimestampMillis = 4102444800000;

final RegExp _uuidPattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
final RegExp _orderingTokenPattern = RegExp(r'^[a-z0-9_-]{1,64}$');
final RegExp _futureFormatPattern = RegExp(r'^\+?(\d+)(?:\.0+)?$');
final RegExp _leadingZerosPattern = RegExp(r'^0+');

/// ID valido per nomi file remoti: UUID minuscolo, charset ristretto.
/// Un ID non validato è path traversal (§4).
bool isValidWebDavId(String id) => _uuidPattern.hasMatch(id);

bool isValidSha256Hex(String value) => _sha256Pattern.hasMatch(value);

String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// MIME allegato -> estensione canonica del file remoto (§4: derivata
/// dal mime noto con allowlist, mai dal nome originale). Null se il
/// mime non è ammesso.
String? webDavAttachmentExtension(String mime) => switch (mime) {
  'application/pdf' => 'pdf',
  'image/jpeg' => 'jpg',
  'image/png' => 'png',
  'image/webp' => 'webp',
  'image/gif' => 'gif',
  _ => null,
};

bool _kindMimeCoherent(String kind, String mime) =>
    webDavAttachmentExtension(mime) != null &&
    ((kind == 'pdf') == (mime == 'application/pdf')) &&
    (kind == 'pdf' || kind == 'image');

class WebDavManifestFolder {
  const WebDavManifestFolder({
    required this.folder,
    this.descendantIds = const [],
  });

  final FolderChangeDto folder;

  /// Solo per tombstone: discendenti noti a chi ha cancellato (§6.6).
  final List<String> descendantIds;
}

class WebDavManifestNote {
  const WebDavManifestNote({
    required this.note,
    required this.contentUpdatedAt,
    required this.sha256,
    required this.size,
  });

  /// Metadati nota; `note.content` è sempre vuoto nel manifest.
  final NoteChangeDto note;

  /// Separato da `note.updatedAt` (metadati): pin/favorite non devono
  /// poter uccidere un edit di testo concorrente (§5).
  final int contentUpdatedAt;

  /// SHA-256 hex del file `.md`; vuoto solo per tombstone senza file.
  final String sha256;
  final int size;
}

class WebDavManifestOrdering {
  const WebDavManifestOrdering({
    required this.version,
    required this.updatedAt,
    required this.deviceId,
    required this.data,
  });

  final int version;
  final int updatedAt;

  /// ID dispositivo ruotabile, presente solo qui (§8).
  final String deviceId;

  /// Stessa forma sanificata di [OrderingState.data].
  final Map<String, dynamic> data;
}

class WebDavManifest {
  const WebDavManifest({
    required this.vaultId,
    required this.generation,
    required this.prevManifestSha256,
    required this.generatedAt,
    this.folders = const [],
    this.notes = const [],
    this.attachments = const [],
    this.ordering,
  });

  final String vaultId;

  /// Monotona, incrementata a ogni scrittura (§5).
  final int generation;

  /// SHA-256 hex dei byte del manifest precedente; null al primo sync.
  final String? prevManifestSha256;
  final int generatedAt;
  final List<WebDavManifestFolder> folders;
  final List<WebDavManifestNote> notes;
  final List<AttachmentChangeDto> attachments;
  final WebDavManifestOrdering? ordering;

  /// Serializza in JSON canonico (chiavi ordinate, liste ordinate per
  /// id) con `checksum` = SHA-256 del payload canonico senza checksum.
  /// Valida prima: un manifest locale invalido non deve mai partire.
  List<int> encode() {
    try {
      // Stima preventiva PRIMA di validazione pesante e canonical:
      // 50k titoli da 10k caratteri sono 500M di JSON logico e non
      // devono mai essere materializzati per scoprire che sforano.
      _requireEncodedWithinCap();
      _validate();
      final payload = _payload();
      final full = {...payload, 'checksum': _checksumOf(payload)};
      final bytes = utf8.encode(_canonicalJson(full));
      if (bytes.length > kWebDavManifestMaxBytes) throw _invalid();
      return bytes;
    } on StackOverflowError {
      throw _invalid();
    }
  }

  String get checksum {
    _requireEncodedWithinCap();
    _validate();
    return _checksumOf(_payload());
  }

  /// Rifiuta prima di qualsiasi canonical se una stima per difetto
  /// (lunghezze delle stringhe + overhead minimo per voce) supera già
  /// il tetto. Solo lunghezze, nessuna scansione dei caratteri e
  /// nessuna allocazione proporzionale al contenuto: una stringa
  /// condivisa da 50k voci costa O(voci), non O(byte logici). Nella
  /// zona grigia (stima per eccesso oltre tetto, per difetto entro)
  /// si raffina con la lunghezza JSON/UTF-8 esatta delle stringhe,
  /// sempre per difetto sull'overhead: nessun manifest legittimo
  /// entro il tetto viene rifiutato qui, il controllo finale resta
  /// sui byte veri.
  void _requireEncodedWithinCap() {
    const cap = kWebDavManifestMaxBytes;
    var fixedLower = 192;
    var upper = 1024;
    final strings = <String>[];

    void addFixed(int lower, int upperDelta) {
      fixedLower += lower;
      upper = upper > cap ? upper : upper + upperDelta;
      if (fixedLower > cap) throw _invalid();
    }

    void addString(String? value) {
      if (value == null) {
        addFixed(4, 4);
        return;
      }
      strings.add(value);
      fixedLower += value.length + 2; // byte >= code unit, più virgolette
      if (fixedLower > cap) throw _invalid();
      upper = upper > cap ? upper : upper + value.length * 6 + 8;
    }

    addString(vaultId);
    addString(prevManifestSha256);
    for (final entry in folders) {
      addFixed(56, 384);
      addString(entry.folder.id);
      addString(entry.folder.name);
      addString(entry.folder.parentId);
      for (final id in entry.descendantIds) {
        addFixed(1, 4);
        addString(id);
      }
    }
    for (final entry in notes) {
      addFixed(160, 512);
      addString(entry.note.id);
      addString(entry.note.title);
      addString(entry.note.folderId);
      addString(entry.sha256);
    }
    for (final a in attachments) {
      addFixed(144, 512);
      addString(a.id);
      addString(a.name);
      addString(a.folderId);
      addString(a.kind);
      addString(a.mime);
      addString(a.sha256);
    }
    final o = ordering;
    if (o != null) {
      addFixed(48, 256);
      addString(o.deviceId);
      // Traversata iterativa con tetto nodi espansi: DAG condiviso o
      // ciclo si fermano al tetto, non all'esaurimento della memoria.
      var nodes = 0;
      final stack = <Object?>[o.data];
      while (stack.isNotEmpty) {
        final current = stack.removeLast();
        if (current is Map) {
          for (final entry in current.entries) {
            if (++nodes > kWebDavManifestMaxOrderingNodes) throw _invalid();
            final key = entry.key;
            if (key is! String) throw _invalid();
            addString(key);
            stack.add(entry.value);
          }
        } else if (current is List) {
          for (final value in current) {
            if (++nodes > kWebDavManifestMaxOrderingNodes) throw _invalid();
            stack.add(value);
          }
        } else if (current is String) {
          addString(current);
        } else if (current is num || current is bool || current == null) {
          addFixed(1, 24);
        } else {
          throw _invalid();
        }
      }
    }

    if (upper <= cap) return;
    // Zona grigia: raffina le stringhe al byte esatto (per difetto
    // sull'overhead fisso già in fixedLower senza le lunghezze).
    var exact = fixedLower;
    for (final value in strings) {
      exact += _jsonStringBytes(value) - (value.length + 2);
      if (exact > cap) throw _invalid();
    }
  }

  /// Parsa e valida un manifest remoto. Lancia [WebDavException] con
  /// kind `unsupportedFormat` / `checksumMismatch` / `validation` /
  /// `invalidResponse`; non restituisce mai dati parziali.
  static WebDavManifest decode(List<int> bytes) {
    if (bytes.length > kWebDavManifestMaxBytes) {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    }
    final String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    }
    // Pre-scan iterativo: profondità e chiavi duplicate rifiutate prima
    // di jsonDecode (annidamento ostile = StackOverflow nel parser).
    // Ma un manifest FUTURO deve dare unsupportedFormat anche se il
    // resto è annidato/duplicato/troncato oltre i nostri tetti: se il
    // format di primo livello è riconoscibile e > supportato, quello
    // vince su ogni altro errore di parsing.
    final Object? decoded;
    try {
      _prescanJson(text);
      decoded = jsonDecode(text);
    } on WebDavException {
      _throwIfRecognizableFutureFormat(text);
      rethrow;
    } on FormatException {
      _throwIfRecognizableFutureFormat(text);
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    } on StackOverflowError {
      _throwIfRecognizableFutureFormat(text);
      throw _invalid();
    }
    if (decoded is! Map<String, dynamic>) {
      _throwIfRecognizableFutureFormat(text);
      throw _invalid();
    }
    // Format PRIMA delle chiavi strict: un manifest futuro con campi
    // nuovi deve dare unsupportedFormat, non validation (§5). Forme
    // riconoscibili oltre l'int: 2.0, "2", interi oltre int64 (che
    // jsonDecode rende double). Un format 1 in forma sbagliata
    // (1.0/"1") resta validation: non è un futuro, è malformato.
    final format = decoded['format'];
    final future = _futureFormatOf(format);
    if (future != null) throw WebDavUnsupportedFormatException(future);
    if (format is! int || format != kWebDavManifestFormat) throw _invalid();
    _requireKeys(
      decoded,
      const {
        'format',
        'vault_id',
        'generation',
        'prev_manifest_sha256',
        'checksum',
        'generated_at',
        'folders',
        'notes',
        'attachments',
        'ordering',
      },
      optional: const {'ordering'},
    );
    final manifest = WebDavManifest(
      vaultId: _string(decoded, 'vault_id'),
      generation: _int(decoded, 'generation'),
      prevManifestSha256: _nullableString(decoded, 'prev_manifest_sha256'),
      generatedAt: _int(decoded, 'generated_at'),
      folders: _list(
        decoded,
        'folders',
        kWebDavManifestMaxFolders,
      ).map(_decodeFolder).toList(),
      notes: _list(
        decoded,
        'notes',
        kWebDavManifestMaxNotes,
      ).map(_decodeNote).toList(),
      attachments: _list(
        decoded,
        'attachments',
        kWebDavManifestMaxAttachments,
      ).map(_decodeAttachment).toList(),
      ordering: decoded['ordering'] == null
          ? null
          : _decodeOrdering(decoded['ordering']),
    );
    // Checksum PRIMA della validazione semantica pesante: un manifest
    // troncato/corrotto si scarta senza pagare O(n) di controlli. Non
    // indebolisce nulla: chi è ostile può calcolare un checksum valido,
    // e in quel caso _validate gira comunque per intero.
    final declared = decoded['checksum'];
    if (declared is! String || !isValidSha256Hex(declared)) throw _invalid();
    final String computed;
    try {
      computed = _checksumOf(manifest._payload());
    } on StackOverflowError {
      throw _invalid();
    }
    if (declared != computed) {
      throw const WebDavException(WebDavErrorKind.checksumMismatch);
    }
    manifest._validate();
    return manifest;
  }

  Map<String, dynamic> _payload() => {
    'format': kWebDavManifestFormat,
    'vault_id': vaultId,
    'generation': generation,
    'prev_manifest_sha256': prevManifestSha256,
    'generated_at': generatedAt,
    'folders': [
      for (final f in _sorted(folders, (e) => e.folder.id))
        {
          ...f.folder.toJson(),
          if (f.descendantIds.isNotEmpty)
            'descendant_ids': [...f.descendantIds]..sort(),
        },
    ],
    'notes': [
      for (final n in _sorted(notes, (e) => e.note.id))
        {
          ...n.note.toJson()..remove('content'),
          'content_updated_at': n.contentUpdatedAt,
          'sha256': n.sha256,
          'size': n.size,
        },
    ],
    'attachments': [
      for (final a in _sorted(attachments, (e) => e.id)) a.toJson(),
    ],
    if (ordering != null)
      'ordering': {
        'version': ordering!.version,
        'updated_at': ordering!.updatedAt,
        'device_id': ordering!.deviceId,
        'data': OrderingState.fromJson({'version': 0, 'data': ordering!.data})
            .data,
      },
  };

  static List<T> _sorted<T>(List<T> items, String Function(T) id) =>
      [...items]..sort((a, b) => id(a).compareTo(id(b)));

  static String _checksumOf(Map<String, dynamic> payload) =>
      sha256Hex(utf8.encode(_canonicalJson(payload)));

  void _validate() {
    if (!isValidWebDavId(vaultId)) throw _invalid();
    if (generation < 1 || generation > 9007199254740991) throw _invalid();
    if (prevManifestSha256 != null && !isValidSha256Hex(prevManifestSha256!)) {
      throw _invalid();
    }
    // Coerenza catena: generation 1 è la prima (niente prev), oltre
    // deve esistere il hash del manifest precedente (§5).
    if ((generation == 1) != (prevManifestSha256 == null)) throw _invalid();
    _timestamp(generatedAt);
    if (folders.length > kWebDavManifestMaxFolders ||
        notes.length > kWebDavManifestMaxNotes ||
        attachments.length > kWebDavManifestMaxAttachments) {
      throw _invalid();
    }

    final folderIds = <String>{};
    final allIds = <String>{vaultId};
    var descendantTotal = 0;
    for (final entry in folders) {
      final f = entry.folder;
      _id(f.id);
      if (!folderIds.add(f.id) || !allIds.add(f.id)) throw _invalid();
      _text(f.name, 1000);
      if (f.parentId != null) _id(f.parentId!);
      if (f.parentId == f.id) throw _invalid();
      _timestamp(f.updatedAt);
      if (f.deletedAt != null) _timestamp(f.deletedAt!);
      if (entry.descendantIds.isNotEmpty && f.deletedAt == null) {
        throw _invalid();
      }
      descendantTotal += entry.descendantIds.length;
      if (descendantTotal > kWebDavManifestMaxDescendants) throw _invalid();
      final seen = <String>{};
      for (final id in entry.descendantIds) {
        _id(id);
        if (!seen.add(id)) throw _invalid();
      }
    }
    // Riferimenti e aciclicità in O(n): DFS iterativa memoizzata
    // (0=ignoto, 1=in visita, 2=ok). Una catena da 10k cartelle non deve
    // costare O(n^2) né traboccare lo stack.
    final parentOf = {for (final e in folders) e.folder.id: e.folder.parentId};
    final state = <String, int>{};
    for (final entry in folders) {
      var current = entry.folder.id;
      final path = <String>[];
      while (true) {
        final mark = state[current] ?? 0;
        if (mark == 2) break;
        if (mark == 1) throw _invalid(); // ciclo
        state[current] = 1;
        path.add(current);
        final parent = parentOf[current];
        if (parent == null) break;
        if (!folderIds.contains(parent)) throw _invalid();
        current = parent;
      }
      for (final id in path) {
        state[id] = 2;
      }
    }

    final noteIds = <String>{};
    for (final entry in notes) {
      final n = entry.note;
      _id(n.id);
      if (!noteIds.add(n.id) || !allIds.add(n.id)) throw _invalid();
      if (n.content.isNotEmpty) throw _invalid();
      _text(n.title, 10000);
      if (n.folderId != null &&
          (!_uuidPattern.hasMatch(n.folderId!) ||
              !folderIds.contains(n.folderId))) {
        throw _invalid();
      }
      if (n.orderIndex < 0 || n.orderIndex > 0x7fffffff) throw _invalid();
      _timestamp(n.createdAt);
      _timestamp(n.updatedAt);
      if (n.deletedAt != null) {
        _timestamp(n.deletedAt!);
        if (n.deletedAt! < n.createdAt) throw _invalid();
      }
      _timestamp(entry.contentUpdatedAt);
      if (entry.size < 0 || entry.size > kWebDavNoteMaxBytes) throw _invalid();
      if (n.deletedAt == null) {
        if (!isValidSha256Hex(entry.sha256)) throw _invalid();
      } else if (entry.sha256.isNotEmpty && !isValidSha256Hex(entry.sha256)) {
        throw _invalid();
      }
    }

    final attachmentIds = <String>{};
    for (final a in attachments) {
      _id(a.id);
      if (!attachmentIds.add(a.id) || !allIds.add(a.id)) throw _invalid();
      _text(a.name, 512);
      if (a.name.contains('/') || a.name.contains(r'\')) throw _invalid();
      if (a.folderId != null &&
          (!_uuidPattern.hasMatch(a.folderId!) ||
              !folderIds.contains(a.folderId))) {
        throw _invalid();
      }
      if (!_kindMimeCoherent(a.kind, a.mime)) throw _invalid();
      if (a.sizeBytes < 0 || a.sizeBytes > kWebDavAttachmentMaxBytes) {
        throw _invalid();
      }
      _timestamp(a.createdAt);
      _timestamp(a.updatedAt);
      if (a.deletedAt != null) {
        _timestamp(a.deletedAt!);
        if (a.deletedAt! < a.createdAt) throw _invalid();
      }
      if (a.deletedAt == null) {
        if (!isValidSha256Hex(a.sha256) || a.sizeBytes == 0) throw _invalid();
      } else if (a.sha256.isNotEmpty && !isValidSha256Hex(a.sha256)) {
        throw _invalid();
      }
    }

    // descendant_ids: solo entità note nel manifest, mai la cartella
    // stessa e mai il vaultId (allIds lo contiene per l'unicità degli
    // id entità, ma il vault non è una vittima di tombstone: un
    // tombstone ostile non inventa vittime).
    for (final entry in folders) {
      for (final id in entry.descendantIds) {
        if (id == entry.folder.id || id == vaultId || !allIds.contains(id)) {
          throw _invalid();
        }
      }
    }

    final o = ordering;
    if (o != null) {
      if (o.version < 0 || o.version > 0x7fffffff) throw _invalid();
      _timestamp(o.updatedAt);
      if (!isValidWebDavId(o.deviceId)) throw _invalid();
      _validateOrderingData(o.data);
    }
  }

  static void _validateOrderingData(Map<String, dynamic> data) {
    // Profondità prima di qualsiasi ricorsione (canonical/sanitize):
    // un ordering annidato ostile non deve traboccare lo stack, in
    // decode come in encode.
    _requireShallow(data, 8);
    for (final key in data.keys) {
      if (!const {'folders', 'sort_modes', 'folder_orders'}.contains(key)) {
        throw _invalid();
      }
    }
    // Tetti strutturali PRIMA di sanitize/canonical: una mappa con
    // milioni di voci o chiavi enormi non deve essere serializzata
    // per scoprire che è fuori contratto.
    final token = _orderingTokenPattern;
    final foldersMap = data['folders'];
    if (foldersMap != null) {
      if (foldersMap is! Map || foldersMap.length > kWebDavManifestMaxFolders) {
        throw _invalid();
      }
      for (final entry in foldersMap.entries) {
        if (entry.key is! String ||
            !isValidWebDavId(entry.key as String) ||
            entry.value is! int ||
            (entry.value as int) < 0 ||
            (entry.value as int) > 0x7fffffff) {
          throw _invalid();
        }
      }
    }
    final sortModes = data['sort_modes'];
    if (sortModes != null) {
      if (sortModes is! Map || sortModes.length > 100) throw _invalid();
      for (final entry in sortModes.entries) {
        if (entry.key is! String ||
            !token.hasMatch(entry.key as String) ||
            entry.value is! String ||
            !token.hasMatch(entry.value as String)) {
          throw _invalid();
        }
      }
    }
    var entries = 0;
    final folderOrders = data['folder_orders'];
    if (folderOrders != null) {
      if (folderOrders is! Map ||
          folderOrders.length > kWebDavManifestMaxFolders + 2) {
        throw _invalid();
      }
      for (final entry in folderOrders.entries) {
        final key = entry.key;
        if (key is! String ||
            !(isValidWebDavId(key) || key == 'root' || key == 'all')) {
          throw _invalid();
        }
        final value = entry.value;
        if (value is! List) throw _invalid();
        entries += value.length;
        if (entries > kWebDavManifestMaxNotes) throw _invalid();
        final seen = <String>{};
        for (final id in value) {
          if (id is! String || !isValidWebDavId(id) || !seen.add(id)) {
            throw _invalid();
          }
        }
      }
    }
    // Ora canonical è limitato dai tetti sopra (pochi MiB al massimo).
    final sanitized = OrderingState.fromJson({'version': 0, 'data': data}).data;
    // La forma sanificata deve coincidere sulle chiavi presenti: niente
    // valori scartati in silenzio da un manifest ostile.
    final expected = {for (final key in data.keys) key: sanitized[key]};
    final canonical = _canonicalJson(data);
    if (_canonicalJson(expected) != canonical) throw _invalid();
    if (canonical.length > 1024 * 1024 ||
        utf8.encode(canonical).length > 1024 * 1024) {
      throw _invalid();
    }
  }
}

WebDavException _invalid() => const WebDavException(WebDavErrorKind.validation);

void _id(String id) {
  if (!isValidWebDavId(id)) throw _invalid();
}

void _timestamp(int value) {
  if (value < 0 || value > kWebDavMaxTimestampMillis) throw _invalid();
}

void _text(String value, int maxLength) {
  if (value.length > maxLength) throw _invalid();
  for (final rune in value.runes) {
    if (rune < 0x20 && rune != 0x09 && rune != 0x0a) throw _invalid();
    if (rune == 0x7f) throw _invalid();
    // Bidi override/isolate e marcatori direzionali: spoofing visivo.
    if ((rune >= 0x202a && rune <= 0x202e) ||
        (rune >= 0x2066 && rune <= 0x2069) ||
        rune == 0x200e ||
        rune == 0x200f ||
        rune == 0xfeff) {
      throw _invalid();
    }
  }
}

/// Byte di una stringa come valore JSON canonico UTF-8 (virgolette
/// incluse), per difetto: serve solo a rifiutare in anticipo ciò che
/// sfora di sicuro, mai a rifiutare ciò che potrebbe starci.
int _jsonStringBytes(String value) {
  var bytes = 2;
  final units = value.codeUnits;
  for (var i = 0; i < units.length; i++) {
    final unit = units[i];
    if (unit == 0x22 || unit == 0x5c) {
      bytes += 2; // \" \\
    } else if (unit < 0x20) {
      // \b \f \n \r \t corti, gli altri \u00XX.
      bytes +=
          (unit == 0x08 ||
              unit == 0x09 ||
              unit == 0x0a ||
              unit == 0x0c ||
              unit == 0x0d)
          ? 2
          : 6;
    } else if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (unit >= 0xd800 && unit <= 0xdbff) {
      if (i + 1 < units.length &&
          units[i + 1] >= 0xdc00 &&
          units[i + 1] <= 0xdfff) {
        bytes += 4; // coppia surrogata: un rune, 4 byte UTF-8
        i++;
      } else {
        bytes += 6; // surrogato solitario: jsonEncode lo escapa
      }
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      bytes += 6;
    } else {
      bytes += 3;
    }
    if (bytes > kWebDavManifestMaxBytes) return bytes;
  }
  return bytes;
}

/// JSON canonico: chiavi ordinate ricorsivamente, nessun whitespace.
/// Solo tipi JSON già validati (String/int/bool/null/List/Map).
String _canonicalJson(Object? value) => switch (value) {
  null => 'null',
  bool b => b ? 'true' : 'false',
  int i => '$i',
  String s => jsonEncode(s),
  List list => '[${list.map(_canonicalJson).join(',')}]',
  Map map => () {
    final keys = map.keys.map((k) => k as String).toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${_canonicalJson(map[k])}').join(',')}}';
  }(),
  _ => throw _invalid(),
};

void _requireKeys(
  Map<String, dynamic> map,
  Set<String> allowed, {
  Set<String> optional = const {},
}) {
  for (final key in map.keys) {
    if (!allowed.contains(key)) throw _invalid();
  }
  for (final key in allowed.difference(optional)) {
    if (!map.containsKey(key)) throw _invalid();
  }
}

String _string(Map<String, dynamic> map, String key) {
  final value = map[key];
  if (value is! String) throw _invalid();
  return value;
}

String? _nullableString(Map<String, dynamic> map, String key) {
  final value = map[key];
  if (value == null) return null;
  if (value is! String) throw _invalid();
  return value;
}

int _int(Map<String, dynamic> map, String key) {
  final value = map[key];
  if (value is! int) throw _invalid();
  return value;
}

int? _nullableInt(Map<String, dynamic> map, String key) {
  final value = map[key];
  if (value == null) return null;
  if (value is! int) throw _invalid();
  return value;
}

bool _bool(Map<String, dynamic> map, String key) {
  final value = map[key];
  if (value is! bool) throw _invalid();
  return value;
}

List<Map<String, dynamic>> _list(
  Map<String, dynamic> map,
  String key,
  int maxEntries,
) {
  final value = map[key];
  if (value is! List || value.length > maxEntries) throw _invalid();
  return [
    for (final entry in value)
      if (entry is Map<String, dynamic>) entry else throw _invalid(),
  ];
}

WebDavManifestFolder _decodeFolder(Map<String, dynamic> json) {
  _requireKeys(
    json,
    const {
      'id',
      'name',
      'parent_id',
      'updated_at',
      'deleted_at',
      'descendant_ids',
    },
    optional: const {'descendant_ids'},
  );
  final rawDescendants = json['descendant_ids'];
  final descendants = <String>[];
  if (rawDescendants != null) {
    if (rawDescendants is! List ||
        rawDescendants.length > kWebDavManifestMaxDescendants) {
      throw _invalid();
    }
    for (final id in rawDescendants) {
      if (id is! String) throw _invalid();
      descendants.add(id);
    }
  }
  return WebDavManifestFolder(
    folder: FolderChangeDto(
      id: _string(json, 'id'),
      name: _string(json, 'name'),
      parentId: _nullableString(json, 'parent_id'),
      updatedAt: _int(json, 'updated_at'),
      deletedAt: _nullableInt(json, 'deleted_at'),
    ),
    descendantIds: descendants,
  );
}

WebDavManifestNote _decodeNote(Map<String, dynamic> json) {
  // `content` nel manifest è vietato per costruzione (§5): se c'è, il
  // manifest non è dei nostri o è ostile.
  _requireKeys(json, const {
    'id',
    'title',
    'folder_id',
    'is_favorite',
    'is_pinned',
    'order_index',
    'created_at',
    'updated_at',
    'deleted_at',
    'content_updated_at',
    'sha256',
    'size',
  });
  return WebDavManifestNote(
    note: NoteChangeDto(
      id: _string(json, 'id'),
      title: _string(json, 'title'),
      content: '',
      folderId: _nullableString(json, 'folder_id'),
      isFavorite: _bool(json, 'is_favorite'),
      isPinned: _bool(json, 'is_pinned'),
      orderIndex: _int(json, 'order_index'),
      createdAt: _int(json, 'created_at'),
      updatedAt: _int(json, 'updated_at'),
      deletedAt: _nullableInt(json, 'deleted_at'),
    ),
    contentUpdatedAt: _int(json, 'content_updated_at'),
    sha256: _string(json, 'sha256'),
    size: _int(json, 'size'),
  );
}

AttachmentChangeDto _decodeAttachment(Map<String, dynamic> json) {
  _requireKeys(json, const {
    'id',
    'name',
    'folder_id',
    'kind',
    'mime',
    'size_bytes',
    'sha256',
    'is_favorite',
    'is_pinned',
    'created_at',
    'updated_at',
    'deleted_at',
  });
  return AttachmentChangeDto(
    id: _string(json, 'id'),
    name: _string(json, 'name'),
    folderId: _nullableString(json, 'folder_id'),
    kind: _string(json, 'kind'),
    mime: _string(json, 'mime'),
    sizeBytes: _int(json, 'size_bytes'),
    sha256: _string(json, 'sha256'),
    isFavorite: _bool(json, 'is_favorite'),
    isPinned: _bool(json, 'is_pinned'),
    createdAt: _int(json, 'created_at'),
    updatedAt: _int(json, 'updated_at'),
    deletedAt: _nullableInt(json, 'deleted_at'),
  );
}

WebDavManifestOrdering _decodeOrdering(Object? raw) {
  if (raw is! Map<String, dynamic>) throw _invalid();
  _requireKeys(raw, const {'version', 'updated_at', 'device_id', 'data'});
  final data = raw['data'];
  if (data is! Map<String, dynamic>) throw _invalid();
  return WebDavManifestOrdering(
    version: _int(raw, 'version'),
    updatedAt: _int(raw, 'updated_at'),
    deviceId: _string(raw, 'device_id'),
    data: data,
  );
}

/// Profondità massima JSON accettata nel manifest (legittimo: ~6).
const int kWebDavManifestMaxJsonDepth = 64;

/// Pre-scan iterativo del JSON grezzo: profondità di annidamento e
/// chiavi duplicate negli oggetti, rifiutate prima di jsonDecode.
/// Scansione a stati con stack esplicito, nessuna ricorsione.
void _prescanJson(String text) {
  final units = text.codeUnits;
  var i = 0;
  // Frame: (isObject, chiavi viste o null, attendeChiave)
  final stack = <({bool isObject, Set<String>? keys, bool expectKey})>[];

  String parseString() {
    // units[i] == '"'
    final start = i;
    i++;
    while (i < units.length) {
      final unit = units[i];
      if (unit == 0x5c) {
        i += 2; // escape: salta il carattere escapato
        continue;
      }
      if (unit == 0x22) {
        i++;
        try {
          return jsonDecode(text.substring(start, i)) as String;
        } on FormatException {
          throw const WebDavException(WebDavErrorKind.invalidResponse);
        }
      }
      i++;
    }
    throw const WebDavException(WebDavErrorKind.invalidResponse);
  }

  void afterValue() {
    if (stack.isEmpty) return;
    final top = stack.last;
    if (top.isObject && top.expectKey) {
      // Valore dove attendevamo una chiave: JSON rotto, lascia decidere
      // a jsonDecode; qui interessa solo profondità/duplicate.
      return;
    }
  }

  while (i < units.length) {
    final unit = units[i];
    if (unit == 0x20 || unit == 0x09 || unit == 0x0a || unit == 0x0d) {
      i++;
      continue;
    }
    switch (unit) {
      case 0x7b: // {
        if (stack.length >= kWebDavManifestMaxJsonDepth) throw _invalid();
        stack.add((isObject: true, keys: <String>{}, expectKey: true));
        i++;
      case 0x5b: // [
        if (stack.length >= kWebDavManifestMaxJsonDepth) throw _invalid();
        stack.add((isObject: false, keys: null, expectKey: false));
        i++;
      case 0x7d: // }
      case 0x5d: // ]
        if (stack.isNotEmpty) stack.removeLast();
        i++;
        afterValue();
      case 0x22: // "
        final value = parseString();
        if (stack.isNotEmpty && stack.last.isObject && stack.last.expectKey) {
          if (!stack.last.keys!.add(value)) throw _invalid(); // duplicata
          final top = stack.removeLast();
          stack.add((isObject: true, keys: top.keys, expectKey: false));
        }
      case 0x2c: // ,
        if (stack.isNotEmpty && stack.last.isObject) {
          final top = stack.removeLast();
          stack.add((isObject: true, keys: top.keys, expectKey: true));
        }
        i++;
      case 0x3a: // :
        i++;
      default:
        // Numero/true/false/null: consuma fino a delimitatore.
        while (i < units.length &&
            !const {
              0x20,
              0x09,
              0x0a,
              0x0d,
              0x2c,
              0x7d,
              0x5d,
            }.contains(units[i])) {
          i++;
        }
        afterValue();
    }
  }
}

/// Verifica iterativa che [value] non superi [maxDepth] livelli di
/// Map/List (cicli inclusi: la profondità cresce e scatta il tetto) e
/// che i nodi ESPANSI restino sotto tetto: un DAG condiviso con
/// ramificazione alta espanderebbe esponenzialmente anche a profondità
/// piccola, e lo stack stesso non deve crescere oltre il tetto (i
/// nodi si contano all'inserimento, non all'estrazione).
void _requireShallow(Object? value, int maxDepth) {
  var nodes = 1;
  final stack = <(Object?, int)>[(value, 0)];
  while (stack.isNotEmpty) {
    final (current, depth) = stack.removeLast();
    if (depth > maxDepth) throw _invalid();
    if (current is Map) {
      for (final entry in current.values) {
        if (++nodes > kWebDavManifestMaxOrderingNodes) throw _invalid();
        stack.add((entry, depth + 1));
      }
    } else if (current is List) {
      for (final entry in current) {
        if (++nodes > kWebDavManifestMaxOrderingNodes) throw _invalid();
        stack.add((entry, depth + 1));
      }
    }
  }
}

/// Oltre questo valore il format riportato nell'eccezione è saturato:
/// un intero JSON oltre int64 non sta in un int Dart.
const int _saturatedFormat = 9223372036854775807;

/// Format futuro riconoscibile da un valore già decodificato, o null.
/// Riconoscibili: int > supportato, double integrale >= 2 (2.0 e gli
/// interi oltre int64 che jsonDecode rende double), stringa numerica
/// integrale ("2", "2.0", cifre oltre int64). Non integrale (2.5),
/// negativo, bool/null/oggetti: non è un format, è malformato.
int? _futureFormatOf(Object? value) {
  if (value is int) {
    return value > kWebDavManifestFormat ? value : null;
  }
  if (value is double) {
    if (!value.isFinite || value < 2 || value != value.truncateToDouble()) {
      return null;
    }
    return value >= _saturatedFormat ? _saturatedFormat : value.toInt();
  }
  if (value is String) {
    final match = _futureFormatPattern.firstMatch(value.trim());
    if (match == null) return null;
    final digits = match.group(1)!.replaceFirst(_leadingZerosPattern, '');
    if (digits.isEmpty) return null; // "0", "0.0"
    if (digits.length > 18) return _saturatedFormat;
    final parsed = int.parse(digits);
    return parsed > kWebDavManifestFormat ? parsed : null;
  }
  return null;
}

/// Se il `format` di primo livello è riconoscibile come futuro, lancia
/// [WebDavUnsupportedFormatException]; altrimenti torna in silenzio e
/// l'errore di parsing originale resta quello riportato. Scansione
/// tollerante e iterativa: tollera annidamento profondo, duplicati
/// altrui e troncamenti dopo il format, ma un `format` duplicato è
/// ambiguo e non viene riconosciuto.
void _throwIfRecognizableFutureFormat(String text) {
  final future = _recognizeFutureFormat(text);
  if (future != null) throw WebDavUnsupportedFormatException(future);
}

int? _recognizeFutureFormat(String text) {
  final units = text.codeUnits;
  var i = 0;

  void skipWhitespace() {
    while (i < units.length &&
        (units[i] == 0x20 ||
            units[i] == 0x09 ||
            units[i] == 0x0a ||
            units[i] == 0x0d)) {
      i++;
    }
  }

  // Legge una stringa JSON a partire da units[i] == '"'; null se rotta.
  String? parseString() {
    final start = i;
    i++;
    while (i < units.length) {
      final unit = units[i];
      if (unit == 0x5c) {
        i += 2;
        continue;
      }
      if (unit == 0x22) {
        i++;
        try {
          final decoded = jsonDecode(text.substring(start, i));
          return decoded is String ? decoded : null;
        } on FormatException {
          return null;
        }
      }
      i++;
    }
    return null;
  }

  skipWhitespace();
  if (i >= units.length || units[i] != 0x7b) return null; // non oggetto

  var depth = 0;
  var atKeyPosition = false;
  var formatKeys = 0;
  int? future;

  while (i < units.length) {
    final unit = units[i];
    if (unit == 0x20 || unit == 0x09 || unit == 0x0a || unit == 0x0d) {
      i++;
      continue;
    }
    if (unit == 0x22) {
      // Stringa: chiave solo a profondità 1 in posizione chiave.
      final isKey = depth == 1 && atKeyPosition;
      final value = parseString();
      if (value == null) return null;
      if (!isKey) continue;
      atKeyPosition = false;
      skipWhitespace();
      if (i >= units.length || units[i] != 0x3a) return null; // manca ':'
      i++;
      skipWhitespace();
      if (value != 'format') continue;
      if (++formatKeys > 1) return null; // ambiguo
      if (i >= units.length) return null;
      final first = units[i];
      if (first == 0x22) {
        final raw = parseString();
        if (raw == null) return null;
        future = _futureFormatOf(raw);
      } else if (first == 0x2d || (first >= 0x30 && first <= 0x39)) {
        final start = i;
        while (i < units.length &&
            ((units[i] >= 0x30 && units[i] <= 0x39) ||
                units[i] == 0x2e ||
                units[i] == 0x65 ||
                units[i] == 0x45 ||
                units[i] == 0x2b ||
                units[i] == 0x2d)) {
          i++;
        }
        future = _futureFormatOf(num.tryParse(text.substring(start, i)));
      }
      // Oggetto/array/bool/null come format: non riconoscibile, la
      // scansione prosegue per escludere un secondo format ambiguo.
      continue;
    }
    if (unit == 0x7b || unit == 0x5b) {
      depth++;
      i++;
      if (depth == 1 && unit == 0x7b) atKeyPosition = true;
      continue;
    }
    if (unit == 0x7d || unit == 0x5d) {
      depth--;
      i++;
      if (depth < 0) return null;
      continue;
    }
    if (unit == 0x2c) {
      i++;
      if (depth == 1) atKeyPosition = true;
      continue;
    }
    i++; // ':', numeri e letterali fuori dal format catturato
  }
  return formatKeys == 1 ? future : null;
}
