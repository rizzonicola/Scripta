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
    _validate();
    final payload = _payload();
    final full = {...payload, 'checksum': _checksumOf(payload)};
    return utf8.encode(_canonicalJson(full));
  }

  String get checksum {
    _validate();
    return _checksumOf(_payload());
  }

  /// Parsa e valida un manifest remoto. Lancia [WebDavException] con
  /// kind `unsupportedFormat` / `checksumMismatch` / `validation` /
  /// `invalidResponse`; non restituisce mai dati parziali.
  static WebDavManifest decode(List<int> bytes) {
    if (bytes.length > kWebDavManifestMaxBytes) {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    }
    if (decoded is! Map<String, dynamic>) throw _invalid();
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
    final format = decoded['format'];
    if (format is! int || format < 1) throw _invalid();
    if (format > kWebDavManifestFormat) {
      throw WebDavUnsupportedFormatException(format);
    }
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
    manifest._validate();
    final declared = decoded['checksum'];
    if (declared is! String || !isValidSha256Hex(declared)) throw _invalid();
    if (declared != manifest.checksum) {
      throw const WebDavException(WebDavErrorKind.checksumMismatch);
    }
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
    _timestamp(generatedAt);
    if (folders.length > kWebDavManifestMaxFolders ||
        notes.length > kWebDavManifestMaxNotes ||
        attachments.length > kWebDavManifestMaxAttachments) {
      throw _invalid();
    }

    final folderIds = <String>{};
    var descendantTotal = 0;
    for (final entry in folders) {
      final f = entry.folder;
      _id(f.id);
      if (!folderIds.add(f.id)) throw _invalid();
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
    // Riferimenti e aciclicità delle cartelle.
    final parentOf = {for (final e in folders) e.folder.id: e.folder.parentId};
    for (final entry in folders) {
      var current = entry.folder.parentId;
      final chain = <String>{entry.folder.id};
      while (current != null) {
        if (!folderIds.contains(current) || !chain.add(current)) {
          throw _invalid();
        }
        current = parentOf[current];
      }
    }

    final noteIds = <String>{};
    for (final entry in notes) {
      final n = entry.note;
      _id(n.id);
      if (!noteIds.add(n.id)) throw _invalid();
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
      if (n.deletedAt != null) _timestamp(n.deletedAt!);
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
      if (!attachmentIds.add(a.id)) throw _invalid();
      _text(a.name, 512);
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
      if (a.deletedAt != null) _timestamp(a.deletedAt!);
      if (a.deletedAt == null) {
        if (!isValidSha256Hex(a.sha256) || a.sizeBytes == 0) throw _invalid();
      } else if (a.sha256.isNotEmpty && !isValidSha256Hex(a.sha256)) {
        throw _invalid();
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
    for (final key in data.keys) {
      if (!const {'folders', 'sort_modes', 'folder_orders'}.contains(key)) {
        throw _invalid();
      }
    }
    final sanitized = OrderingState.fromJson({'version': 0, 'data': data}).data;
    // La forma sanificata deve coincidere sulle chiavi presenti: niente
    // valori scartati in silenzio da un manifest ostile.
    final expected = {for (final key in data.keys) key: sanitized[key]};
    if (_canonicalJson(expected) != _canonicalJson(data)) throw _invalid();
    var entries = 0;
    final folderOrders = data['folder_orders'];
    if (folderOrders is Map) {
      for (final value in folderOrders.values) {
        if (value is List) entries += value.length;
      }
    }
    if (entries > kWebDavManifestMaxNotes) throw _invalid();
    if (utf8.encode(_canonicalJson(data)).length > 1024 * 1024) {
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
  }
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
