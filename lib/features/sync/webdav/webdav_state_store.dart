import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../../../core/database/sync_meta_dao.dart';
import '../../../core/services/secure_storage_service.dart'
    show StoredWebDavCredentials;
import 'webdav_etag.dart';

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
    this.fingerprint,
    this.metaFingerprint,
    this.deleted = false,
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

  /// Fingerprint metadati canonico del merge (note/cartelle/allegati).
  /// Null negli stati scritti prima dell'integrazione: il mapping ricade
  /// su [hash] per le cartelle e tratta note/allegati in modo conservativo.
  final String? fingerprint;

  /// Solo allegati: fingerprint dei soli metadati (senza identità blob).
  final String? metaFingerprint;

  /// L'entità era un tombstone all'ultimo sync riuscito.
  final bool deleted;

  Map<String, Object?> toJson() => {
    'h': hash,
    'u': updatedAt,
    'c': contentUpdatedAt,
    if (fingerprint != null) 'f': fingerprint,
    if (metaFingerprint != null) 'm': metaFingerprint,
    if (deleted) 'd': true,
  };

  static WebDavEntityBase? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final hash = raw['h'];
    final updatedAt = raw['u'];
    final contentUpdatedAt = raw['c'];
    if (hash is! String || hash.isEmpty || updatedAt is! int) return null;
    if (updatedAt < 0) return null;
    if (contentUpdatedAt != null &&
        (contentUpdatedAt is! int || contentUpdatedAt < 0)) {
      return null;
    }
    final fingerprint = raw['f'];
    final metaFingerprint = raw['m'];
    return WebDavEntityBase(
      hash: hash,
      updatedAt: updatedAt,
      contentUpdatedAt: contentUpdatedAt is int ? contentUpdatedAt : updatedAt,
      fingerprint: fingerprint is String && fingerprint.isNotEmpty
          ? fingerprint
          : null,
      metaFingerprint: metaFingerprint is String && metaFingerprint.isNotEmpty
          ? metaFingerprint
          : null,
      deleted: raw['d'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is WebDavEntityBase &&
      other.hash == hash &&
      other.updatedAt == updatedAt &&
      other.contentUpdatedAt == contentUpdatedAt &&
      other.fingerprint == fingerprint &&
      other.metaFingerprint == metaFingerprint &&
      other.deleted == deleted;

  @override
  int get hashCode => Object.hash(
    hash,
    updatedAt,
    contentUpdatedAt,
    fingerprint,
    metaFingerprint,
    deleted,
  );
}

/// ETag/size/mtime di un file remoto visti all'ultimo giro: confronto
/// economico via PROPFIND per rilevare modifiche esterne senza scaricare
/// tutto (design §6.4). Tutti nullable: i server reali omettono spesso
/// l'una o l'altra proprietà; `mtime` ha granularità 1s e non è mai
/// criterio unico.
class WebDavRemoteFileState {
  const WebDavRemoteFileState({this.etag, this.size, this.mtimeMillis});

  /// ETag in forma canonica (webdav_etag.dart): `"<opaco>"` o debole
  /// `W/"<opaco>"`, anche se il server lo dichiara senza virgolette
  /// nel PROPFIND. Null se il server non lo espone. La normalizzazione
  /// avviene a lettura/scrittura JSON e in uguaglianza/hash, così uno
  /// stato salvato prima del fix (forma nuda) migra da solo.
  final String? etag;
  final int? size;
  final int? mtimeMillis;

  bool get hasStrongEtag => strongETagOrNull(etag) != null;

  Map<String, Object?> toJson() => {
    if (normalizeETag(etag) != null) 'e': normalizeETag(etag),
    if (size != null) 's': size,
    if (mtimeMillis != null) 'm': mtimeMillis,
  };

  static WebDavRemoteFileState? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final etag = raw['e'];
    final size = raw['s'];
    final mtime = raw['m'];
    return WebDavRemoteFileState(
      // ETag vuoto equivale ad assente; forma nuda salvata da una
      // versione precedente normalizzata qui. Size/mtime negativi
      // sono dati corrotti e vengono azzerati, non fidati.
      etag: etag is String ? normalizeETag(etag) : null,
      size: size is int && size >= 0 ? size : null,
      mtimeMillis: mtime is int && mtime >= 0 ? mtime : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is WebDavRemoteFileState &&
      sameETag(other.etag, etag) &&
      other.size == size &&
      other.mtimeMillis == mtimeMillis;

  @override
  int get hashCode => Object.hash(normalizeETag(etag), size, mtimeMillis);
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
    int? nonNegative(Object? v) => v is int && v >= 0 ? v : null;
    return WebDavServerCapabilities(
      preconditionsSupported: pre is bool ? pre : null,
      quotaUsedBytes: nonNegative(qu),
      quotaAvailableBytes: nonNegative(qa),
      checkedAtMillis: nonNegative(at),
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

/// Snapshot ordering base persistito (design §5): senza, il planner non
/// può distinguere una modifica locale di posizionamento da una remota.
class WebDavOrderingBase {
  const WebDavOrderingBase({
    required this.version,
    required this.updatedAt,
    required this.deviceId,
    required this.data,
    required this.dataHash,
  });

  final int version;
  final int updatedAt;
  final String deviceId;
  final Map<String, dynamic> data;
  final String dataHash;

  Map<String, Object?> toJson() => {
    'version': version,
    'updated_at': updatedAt,
    'device_id': deviceId,
    'data': data,
    'data_hash': dataHash,
  };

  static WebDavOrderingBase? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final version = raw['version'];
    final updatedAt = raw['updated_at'];
    final deviceId = raw['device_id'];
    final data = raw['data'];
    final dataHash = raw['data_hash'];
    if (version is! int ||
        version < 0 ||
        updatedAt is! int ||
        updatedAt < 0 ||
        deviceId is! String ||
        deviceId.isEmpty ||
        data is! Map ||
        dataHash is! String ||
        dataHash.isEmpty) {
      return null;
    }
    return WebDavOrderingBase(
      version: version,
      updatedAt: updatedAt,
      deviceId: deviceId,
      data: {
        for (final e in data.entries)
          if (e.key is String) e.key as String: e.value,
      },
      dataHash: dataHash,
    );
  }
}

/// Stato locale WebDAV di UNA identità (URL+username[+cartella]): stato base
/// per entità, file remoti visti, ultimo manifest visto, `vault_id`,
/// capacità server. Mutabile di proposito: un giro lo carica una volta, lo
/// aggiorna in memoria e lo salva una volta (atomicamente, una riga).
class WebDavSyncState {
  WebDavSyncState({
    this.vaultId,
    this.manifestHash,
    this.manifestPrevHash,
    this.manifestGeneration,
    this.manifestGeneratedAt,
    this.capabilities,
    this.ordering,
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

  /// `prev_manifest_sha256` dell'ultimo manifest visto: permette di
  /// riconoscere il recovery da prev fatto da un ALTRO dispositivo
  /// (nuovo main con prev = prev del main corrotto, non = main visto)
  /// senza indebolire la guardia anti-rollback/fork.
  String? manifestPrevHash;
  int? manifestGeneration;
  int? manifestGeneratedAt;

  WebDavServerCapabilities? capabilities;

  /// Ordering all'ultimo sync riuscito; null se mai sincronizzato o
  /// stato scritto da una versione precedente (retrocompatibile).
  WebDavOrderingBase? ordering;

  /// Stato base per entità, chiave `kind:id` (vedi [baseKey]). I tombstone
  /// locali NON vivono qui: restano nelle tabelle note/cartelle;
  /// azzerare questo stato non li tocca, ma un cambio identità WebDAV
  /// azzera anche le tabelle senza reinserirli né propagarli sulla
  /// nuova identità (stessa identità: nessun wipe, intatti).
  final Map<String, WebDavEntityBase> base;

  /// File remoti visti, chiave = percorso relativo alla cartella dedicata
  /// (es. `notes/<id>.md`, `manifest.json`).
  final Map<String, WebDavRemoteFileState> files;

  /// Storia di sync presente in qualsiasi forma: identità libreria,
  /// manifest visto (hash/prev/generation/generatedAt), base, file
  /// visti o ordering base. Le sole capacità server NON sono storia:
  /// non provano che un sync sia mai riuscito e non devono bloccare
  /// un primo sync.
  ///
  /// Stati realmente scrivibili: lo stato si persiste solo a giro
  /// riuscito (o backfill prev su stato già riuscito), sempre con
  /// [vaultId] e [manifestHash] valorizzati; un primo sync interrotto
  /// non scrive nessuna riga. Quindi storia senza vault o senza hash
  /// manifest non è una ripresa legittima: è uno stato parziale/
  /// corrotto ([hasPartialHistory]).
  bool get hasSyncHistory =>
      vaultId != null ||
      manifestHash != null ||
      manifestPrevHash != null ||
      manifestGeneration != null ||
      manifestGeneratedAt != null ||
      base.isNotEmpty ||
      files.isNotEmpty ||
      ordering != null;

  /// Storia presente ma incompleta: manca l'identità della libreria
  /// o l'hash dell'ultimo manifest, che un sync riuscito scrive
  /// sempre insieme. Adottare il vault remoto o ricreare
  /// cartella/manifest da qui sarebbe silenzioso e irreversibile per
  /// gli altri dispositivi: blocco con recupero esplicito. Base
  /// vuota senza storia resta il normale primo sync (anche libreria
  /// vuota sincronizzata ha vault+hash, base vuota ma storia sana).
  bool get hasPartialHistory =>
      hasSyncHistory && (vaultId == null || manifestHash == null);

  bool get isEmpty => !hasSyncHistory;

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
    if (manifestPrevHash != null) 'manifest_prev_hash': manifestPrevHash,
    if (manifestGeneration != null) 'manifest_generation': manifestGeneration,
    if (manifestGeneratedAt != null)
      'manifest_generated_at': manifestGeneratedAt,
    if (capabilities != null) 'capabilities': capabilities!.toJson(),
    if (ordering != null) 'ordering': ordering!.toJson(),
    'base': {for (final e in base.entries) e.key: e.value.toJson()},
    'files': {for (final e in files.entries) e.key: e.value.toJson()},
  };

  /// Parsing rigido sui campi di fiducia, tollerante sulle singole voci.
  ///
  /// Rigido (lancia [FormatException]): JSON illeggibile, `v` diverso
  /// dall'intero 1 (assente, `1.0`, tipo errato o versione futura),
  /// `vault_id`/`manifest_hash`/`manifest_generation`/
  /// `manifest_generated_at` presenti ma di tipo errato, vuoti (anche solo
  /// spazi) o negativi, e contenitori `base`/`files`/`capabilities`
  /// presenti ma non oggetti. Trattare uno stato così come "vuoto"
  /// perderebbe `vault_id` e guardia anti-regressione in silenzio: il
  /// chiamante decide (reset esplicito o stop).
  ///
  /// Tollerante: una voce `base`/`files` malformata viene scartata senza
  /// invalidare il resto (hash vuoto, timestamp negativi, chiavi file con
  /// traversal, tipi di entità sconosciuti).
  static WebDavSyncState fromJsonString(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const FormatException('stato WebDAV: struttura non valida');
    }
    // Il tipo conta: `1.0` (double) non è la versione 1 scritta da
    // [toJson], anche se `1.0 == 1` in Dart.
    final version = decoded['v'];
    if (version is! int || version != 1) {
      throw FormatException(
        'stato WebDAV: versione non supportata (${decoded['v']})',
      );
    }
    String? strictString(String key) {
      final value = decoded[key];
      if (value == null) return null;
      if (value is! String || value.trim().isEmpty) {
        throw FormatException('stato WebDAV: $key non valido');
      }
      return value;
    }

    int? strictNonNegativeInt(String key) {
      final value = decoded[key];
      if (value == null) return null;
      if (value is! int || value < 0) {
        throw FormatException('stato WebDAV: $key non valido');
      }
      return value;
    }

    // Contenitore presente ma di tipo errato = stato corrotto, non
    // contenitore vuoto: azzerare base/files/capabilities in silenzio
    // perderebbe stato base e capacità rilevate. Null = assente, come
    // per gli altri campi opzionali.
    Map<dynamic, dynamic>? strictContainer(String key) {
      final value = decoded[key];
      if (value == null) return null;
      if (value is! Map) {
        throw FormatException('stato WebDAV: $key non valido');
      }
      return value;
    }

    final base = <String, WebDavEntityBase>{};
    final rawBase = strictContainer('base');
    if (rawBase != null) {
      for (final entry in rawBase.entries) {
        final key = entry.key;
        if (key is! String || !_isValidBaseKey(key)) continue;
        final parsed = WebDavEntityBase.fromJson(entry.value);
        if (parsed != null) base[key] = parsed;
      }
    }
    final files = <String, WebDavRemoteFileState>{};
    final rawFiles = strictContainer('files');
    if (rawFiles != null) {
      for (final entry in rawFiles.entries) {
        final key = entry.key;
        if (key is! String || !_isValidFileKey(key)) continue;
        final parsed = WebDavRemoteFileState.fromJson(entry.value);
        if (parsed != null) files[key] = parsed;
      }
    }
    return WebDavSyncState(
      vaultId: strictString('vault_id'),
      manifestHash: strictString('manifest_hash'),
      manifestPrevHash: strictString('manifest_prev_hash'),
      manifestGeneration: strictNonNegativeInt('manifest_generation'),
      manifestGeneratedAt: strictNonNegativeInt('manifest_generated_at'),
      capabilities: switch (strictContainer('capabilities')) {
        null => null,
        final raw => WebDavServerCapabilities.fromJson(raw),
      },
      ordering: WebDavOrderingBase.fromJson(decoded['ordering']),
      base: base,
      files: files,
    );
  }

  static bool _isValidBaseKey(String key) {
    for (final kind in WebDavEntityKind.values) {
      final prefix = '${kind.name}:';
      if (key.startsWith(prefix)) return key.length > prefix.length;
    }
    return false;
  }

  /// Chiave file = percorso relativo pulito sotto la cartella dedicata:
  /// niente assoluti, backslash, segmenti vuoti/`.`/`..` o controlli. Una
  /// chiave con traversal nello stato locale è corruzione (o manomissione)
  /// e viene scartata, mai usata per costruire percorsi.
  static bool _isValidFileKey(String key) {
    if (key.isEmpty || key.startsWith('/') || key.contains(r'\')) {
      return false;
    }
    if (key.runes.any((r) => r < 0x20 || r == 0x7f)) return false;
    return key
        .split('/')
        .every(
          (segment) => segment.isNotEmpty && segment != '.' && segment != '..',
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
  /// `vault_id` resta comunque obbligatorio). La cartella segmenta nella
  /// forma normalizzata (trim, default se vuota: la stessa di
  /// [StoredWebDavCredentials.normalized]), così credenziali non ancora
  /// normalizzate e bundle salvato cadono sullo stesso segmento.
  factory WebDavStateStore.forCredentials(
    StoredWebDavCredentials credentials, {
    bool includeFolder = true,
    SyncMetaDao? dao,
  }) {
    final folder = credentials.folder.trim();
    final identity = includeFolder
        ? jsonEncode([
            credentials.identityKey,
            folder.isEmpty ? StoredWebDavCredentials.defaultFolder : folder,
          ])
        : credentials.identityKey;
    return WebDavStateStore(identityKey: identity, dao: dao);
  }

  static const _prefix = 'webdav:v1:';

  /// Prefisso di TUTTO lo stato WebDAV, ogni versione: il reset da cambio
  /// trasporto non deve lasciare indietro stato di una versione futura.
  static const _allPrefix = 'webdav:';

  final String _segment;
  final SyncMetaDao _dao;

  String get _key => '$_prefix$_segment:state';

  /// Stato salvato, o stato vuoto se questa identità non ha mai sincronizzato.
  /// Lancia [FormatException] se il valore presente è corrotto o di una
  /// versione futura (vedi [WebDavSyncState.fromJsonString]).
  Future<WebDavSyncState> load({DatabaseExecutor? executor}) async {
    final raw = await _dao.getMetaValue(_key, executor: executor);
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
      _allPrefix,
      executor: executor,
    );
  }
}
