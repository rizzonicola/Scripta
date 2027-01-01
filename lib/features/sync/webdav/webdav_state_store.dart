import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../../../core/database/sync_meta_dao.dart';
import '../../../core/services/secure_storage_service.dart'
    show StoredWebDavCredentials;

/// Tipo di entità a cui si riferisce uno stato base. Gli ID sono UUID e non
/// collidono tra tipi in pratica, ma il prefisso rende la chiave
/// inequivocabile anche con ID importati/remappati.
enum WebDavEntityKind { note, folder, attachment }

/// Stato base di un'entità all'ultimo sync WebDAV riuscito: è il terzo
/// punto di confronto (locale / remoto / base) che distingue "cambiata da
/// un lato" da "cambiata da entrambi" (design §5, §7).
class WebDavEntityBase {
  const WebDavEntityBase({
    required this.hash,
    required this.updatedAt,
    required this.contentUpdatedAt,
  });

  /// Hash del contenuto all'ultimo sync (per le note: sha256 del `.md`;
  /// per cartelle/allegati: hash canonico dei metadati, definito dal merge).
  final String hash;

  /// `updatedAt` metadati all'ultimo sync (millis).
  final int updatedAt;

  /// `content_updated_at` all'ultimo sync (millis), separato dai metadati:
  /// pin/favorite/ordine non devono far sembrare cambiato il testo. Per le
  /// entità senza contenuto separato vale [updatedAt].
  final int contentUpdatedAt;

  Map<String, Object?> toJson() => {
    'h': hash,
    'u': updatedAt,
    'c': contentUpdatedAt,
  };

  static WebDavEntityBase? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final hash = raw['h'];
    final updatedAt = raw['u'];
    final contentUpdatedAt = raw['c'];
    if (hash is! String || updatedAt is! int) return null;
    return WebDavEntityBase(
      hash: hash,
      updatedAt: updatedAt,
      contentUpdatedAt: contentUpdatedAt is int ? contentUpdatedAt : updatedAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is WebDavEntityBase &&
      other.hash == hash &&
      other.updatedAt == updatedAt &&
      other.contentUpdatedAt == contentUpdatedAt;

  @override
  int get hashCode => Object.hash(hash, updatedAt, contentUpdatedAt);
}

/// ETag/size/mtime di un file remoto visti all'ultimo giro: confronto
/// economico via PROPFIND per rilevare modifiche esterne senza scaricare
/// tutto (design §6.4). Tutti nullable: i server reali omettono spesso
/// l'una o l'altra proprietà; `mtime` ha granularità 1s e non è mai
/// criterio unico.
class WebDavRemoteFileState {
  const WebDavRemoteFileState({this.etag, this.size, this.mtimeMillis});

  /// ETag come dichiarato dal server, virgolette incluse; debole se inizia
  /// con `W/`. Null se il server non lo espone.
  final String? etag;
  final int? size;
  final int? mtimeMillis;

  bool get hasStrongEtag => etag != null && !etag!.startsWith('W/');

  Map<String, Object?> toJson() => {
    if (etag != null) 'e': etag,
    if (size != null) 's': size,
    if (mtimeMillis != null) 'm': mtimeMillis,
  };

  static WebDavRemoteFileState? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final etag = raw['e'];
    final size = raw['s'];
    final mtime = raw['m'];
    return WebDavRemoteFileState(
      etag: etag is String ? etag : null,
      size: size is int ? size : null,
      mtimeMillis: mtime is int ? mtime : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is WebDavRemoteFileState &&
      other.etag == etag &&
      other.size == size &&
      other.mtimeMillis == mtimeMillis;

  @override
  int get hashCode => Object.hash(etag, size, mtimeMillis);
}

/// Capacità del server rilevate alla verifica connessione (design §10) e
/// memorizzate: evitano di riprovare precondizioni su server che le
/// ignorano e di mostrare una quota inventata. Null = non rilevato.
class WebDavServerCapabilities {
  const WebDavServerCapabilities({
    this.preconditionsSupported,
    this.quotaUsedBytes,
    this.quotaAvailableBytes,
    this.checkedAtMillis,
  });

  /// Esito del test reale `If-Match` volutamente sbagliato (atteso 412).
  /// Falso anche con ETag debole/assente: mai mandare `If-Match` lì.
  final bool? preconditionsSupported;

  /// Quota RFC 4331 se esposta dal server; null = non dichiarata (la UI
  /// non mostra quota, mai "0 B").
  final int? quotaUsedBytes;
  final int? quotaAvailableBytes;

  final int? checkedAtMillis;

  bool get quotaKnown => quotaUsedBytes != null || quotaAvailableBytes != null;

  Map<String, Object?> toJson() => {
    if (preconditionsSupported != null) 'pre': preconditionsSupported,
    if (quotaUsedBytes != null) 'qu': quotaUsedBytes,
    if (quotaAvailableBytes != null) 'qa': quotaAvailableBytes,
    if (checkedAtMillis != null) 'at': checkedAtMillis,
  };

  static WebDavServerCapabilities? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final pre = raw['pre'];
    final qu = raw['qu'];
    final qa = raw['qa'];
    final at = raw['at'];
    return WebDavServerCapabilities(
      preconditionsSupported: pre is bool ? pre : null,
      quotaUsedBytes: qu is int ? qu : null,
      quotaAvailableBytes: qa is int ? qa : null,
      checkedAtMillis: at is int ? at : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is WebDavServerCapabilities &&
      other.preconditionsSupported == preconditionsSupported &&
      other.quotaUsedBytes == quotaUsedBytes &&
      other.quotaAvailableBytes == quotaAvailableBytes &&
      other.checkedAtMillis == checkedAtMillis;

  @override
  int get hashCode => Object.hash(
    preconditionsSupported,
    quotaUsedBytes,
    quotaAvailableBytes,
    checkedAtMillis,
  );
}

/// Stato locale WebDAV di UNA identità (URL+username[+cartella]): stato base
/// per entità, file remoti visti, ultimo manifest visto, `vault_id`,
/// capacità server. Mutabile di proposito: un giro lo carica una volta, lo
/// aggiorna in memoria e lo salva una volta (atomicamente, una riga).
class WebDavSyncState {
  WebDavSyncState({
    this.vaultId,
    this.manifestHash,
    this.manifestGeneration,
    this.manifestGeneratedAt,
    this.capabilities,
    Map<String, WebDavEntityBase>? base,
    Map<String, WebDavRemoteFileState>? files,
  }) : base = base ?? {},
       files = files ?? {};

  /// UUID della libreria remota a cui questo stato appartiene. Mismatch col
  /// manifest = stop con conferma, mai merge silenzioso (design §5).
  String? vaultId;

  /// Sha256 dell'ultimo manifest visto/scritto: no-op economico e guardia
  /// anti-regressione insieme a [manifestGeneration]/[manifestGeneratedAt].
  String? manifestHash;
  int? manifestGeneration;
  int? manifestGeneratedAt;

  WebDavServerCapabilities? capabilities;

  /// Stato base per entità, chiave `kind:id` (vedi [baseKey]). I tombstone
  /// locali NON vivono qui: restano nelle tabelle note/cartelle e si
  /// propagano sul nuovo trasporto; azzerare questo stato non li tocca.
  final Map<String, WebDavEntityBase> base;

  /// File remoti visti, chiave = percorso relativo alla cartella dedicata
  /// (es. `notes/<id>.md`, `manifest.json`).
  final Map<String, WebDavRemoteFileState> files;

  bool get isEmpty =>
      vaultId == null && manifestHash == null && base.isEmpty && files.isEmpty;

  static String baseKey(WebDavEntityKind kind, String id) => '${kind.name}:$id';

  WebDavEntityBase? baseFor(WebDavEntityKind kind, String id) =>
      base[baseKey(kind, id)];

  void setBase(WebDavEntityKind kind, String id, WebDavEntityBase value) =>
      base[baseKey(kind, id)] = value;

  void removeBase(WebDavEntityKind kind, String id) =>
      base.remove(baseKey(kind, id));

  Map<String, Object?> toJson() => {
    'v': 1,
    if (vaultId != null) 'vault_id': vaultId,
    if (manifestHash != null) 'manifest_hash': manifestHash,
    if (manifestGeneration != null) 'manifest_generation': manifestGeneration,
    if (manifestGeneratedAt != null)
      'manifest_generated_at': manifestGeneratedAt,
    if (capabilities != null) 'capabilities': capabilities!.toJson(),
    'base': {for (final e in base.entries) e.key: e.value.toJson()},
    'files': {for (final e in files.entries) e.key: e.value.toJson()},
  };

  /// Parsing tollerante sulle singole voci (una voce malformata viene
  /// scartata, non invalida tutto), rigido sulla struttura: JSON illeggibile
  /// o versione futura lanciano [FormatException], perché trattare uno
  /// stato corrotto come "vuoto" perderebbe `vault_id` e stato base in
  /// silenzio. Il chiamante decide (reset esplicito o stop).
  static WebDavSyncState fromJsonString(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const FormatException('stato WebDAV: struttura non valida');
    }
    final version = decoded['v'];
    if (version is! int || version > 1) {
      throw FormatException('stato WebDAV: versione non supportata ($version)');
    }
    String? stringOrNull(Object? v) => v is String ? v : null;
    int? intOrNull(Object? v) => v is int ? v : null;

    final base = <String, WebDavEntityBase>{};
    final rawBase = decoded['base'];
    if (rawBase is Map) {
      for (final entry in rawBase.entries) {
        final parsed = WebDavEntityBase.fromJson(entry.value);
        if (entry.key is String && parsed != null) {
          base[entry.key as String] = parsed;
        }
      }
    }
    final files = <String, WebDavRemoteFileState>{};
    final rawFiles = decoded['files'];
    if (rawFiles is Map) {
      for (final entry in rawFiles.entries) {
        final parsed = WebDavRemoteFileState.fromJson(entry.value);
        if (entry.key is String && parsed != null) {
          files[entry.key as String] = parsed;
        }
      }
    }
    return WebDavSyncState(
      vaultId: stringOrNull(decoded['vault_id']),
      manifestHash: stringOrNull(decoded['manifest_hash']),
      manifestGeneration: intOrNull(decoded['manifest_generation']),
      manifestGeneratedAt: intOrNull(decoded['manifest_generated_at']),
      capabilities: WebDavServerCapabilities.fromJson(decoded['capabilities']),
      base: base,
      files: files,
    );
  }
}

/// Persistenza dello stato WebDAV in `sync_meta` (tabella chiave/valore già
/// esistente: nessuna migrazione di schema), segmentata per identità.
///
/// Segmentazione: la chiave è `webdav:v1:<sha256(identità)>:state`. L'hash
/// tiene fuori dalla chiave URL e username (il path DAV contiene lo
/// username) e rende il reset selettivo un delete per prefisso che non
/// tocca cursore/identità backend né lo stato di altre identità WebDAV.
/// Un blob JSON unico per identità: lettura/scrittura atomiche in una riga,
/// dimensione paragonabile al manifest stesso.
class WebDavStateStore {
  WebDavStateStore({required String identityKey, SyncMetaDao? dao})
    : _segment = sha256.convert(utf8.encode(identityKey)).toString(),
      _dao = dao ?? SyncMetaDao();

  /// Store per le credenziali collegate. [includeFolder] segmenta anche per
  /// cartella: consigliato, così un cambio cartella sullo stesso account non
  /// eredita stato base/vault della cartella precedente (il controllo
  /// `vault_id` resta comunque obbligatorio).
  factory WebDavStateStore.forCredentials(
    StoredWebDavCredentials credentials, {
    bool includeFolder = true,
    SyncMetaDao? dao,
  }) {
    final identity = includeFolder
        ? '${credentials.identityKey}|${credentials.folder}'
        : credentials.identityKey;
    return WebDavStateStore(identityKey: identity, dao: dao);
  }

  static const _prefix = 'webdav:v1:';

  final String _segment;
  final SyncMetaDao _dao;

  String get _key => '$_prefix$_segment:state';

  /// Stato salvato, o stato vuoto se questa identità non ha mai sincronizzato.
  /// Lancia [FormatException] se il valore presente è corrotto o di una
  /// versione futura (vedi [WebDavSyncState.fromJsonString]).
  Future<WebDavSyncState> load() async {
    final raw = await _dao.getMetaValue(_key);
    if (raw == null) return WebDavSyncState();
    return WebDavSyncState.fromJsonString(raw);
  }

  /// Salva l'intero stato in una scrittura. Passando [executor] (la
  /// transazione del chiamante) lo stato base viene aggiornato nella stessa
  /// transazione che applica le righe remote (design §6.7).
  Future<void> save(WebDavSyncState state, {DatabaseExecutor? executor}) {
    return _dao.setMetaValue(
      _key,
      jsonEncode(state.toJson()),
      executor: executor,
    );
  }

  /// Azzera SOLO lo stato di questa identità WebDAV. Non tocca il cursore
  /// backend, l'identità account, altre identità WebDAV, né i tombstone
  /// locali (vivono nelle tabelle dati e devono propagarsi).
  Future<void> reset({DatabaseExecutor? executor}) {
    return _dao.deleteMetaValue(_key, executor: executor);
  }

  /// Azzera lo stato di TUTTE le identità WebDAV (cambio trasporto verso il
  /// backend), senza toccare cursore/identità backend. Restituisce quante
  /// righe ha rimosso.
  static Future<int> resetAll({SyncMetaDao? dao, DatabaseExecutor? executor}) {
    return (dao ?? SyncMetaDao()).deleteMetaByPrefix(
      _prefix,
      executor: executor,
    );
  }
}
