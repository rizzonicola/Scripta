import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../constants/app_constants.dart';
import '../utils/server_url.dart';

/// Sessione completa così com'è salvata nello storage sicuro: token, refresh
/// token, URL del server e identità dell'account. Viene scritta con UNA sola
/// operazione ([SecureStorageService.saveSession]): non esiste una finestra in
/// cui un token del server nuovo resta abbinato all'URL del server vecchio.
class StoredSession {
  const StoredSession({
    required this.token,
    required this.refreshToken,
    required this.serverUrl,
    required this.username,
    required this.userId,
  });

  final String token;
  final String refreshToken;
  final String serverUrl;
  final String username;
  final String userId;

  /// Una sessione è utilizzabile solo se ha token, URL e identità: senza uno
  /// di questi campi non si può sapere a quale server appartiene il token.
  bool get isUsable =>
      token.trim().isNotEmpty &&
      serverUrl.trim().isNotEmpty &&
      userId.trim().isNotEmpty;

  StoredSession copyWith({String? token, String? refreshToken}) =>
      StoredSession(
        token: token ?? this.token,
        refreshToken: refreshToken ?? this.refreshToken,
        serverUrl: serverUrl,
        username: username,
        userId: userId,
      );

  Map<String, Object?> toJson() => {
    'v': 1,
    'token': token,
    'refresh_token': refreshToken,
    'server_url': serverUrl,
    'username': username,
    'user_id': userId,
  };

  static StoredSession? fromJsonString(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final token = decoded['token'];
      final refreshToken = decoded['refresh_token'];
      final serverUrl = decoded['server_url'];
      final username = decoded['username'];
      final userId = decoded['user_id'];
      if (token is! String ||
          refreshToken is! String ||
          serverUrl is! String ||
          username is! String ||
          userId is! String) {
        return null;
      }
      final session = StoredSession(
        token: token,
        refreshToken: refreshToken,
        serverUrl: serverUrl,
        username: username,
        userId: userId,
      );
      return session.isUsable ? session : null;
    } catch (_) {
      return null;
    }
  }
}

/// Credenziali WebDAV così come salvate nello storage sicuro: URL DAV
/// completo (già canonicalizzato in configurazione), username, password app
/// e cartella dedicata. Come la sessione backend viene scritta con UNA sola
/// operazione ([SecureStorageService.saveWebDavCredentials]): non esiste una
/// finestra in cui la password di un account resta abbinata all'URL di un
/// altro. La password app dà accesso a tutti i file dell'account
/// Nextcloud/ownCloud, non solo alla cartella Scripta: è un segreto a tutti
/// gli effetti e non finisce mai in SharedPreferences né nei log.
class StoredWebDavCredentials {
  const StoredWebDavCredentials({
    required this.url,
    required this.username,
    required this.appPassword,
    this.folder = defaultFolder,
  });

  static const defaultFolder = 'Scripta';

  final String url;
  final String username;
  final String appPassword;

  /// Nome singolo della cartella dedicata sul server (niente percorsi:
  /// stessa regola del client WebDAV, [isValidFolderName]).
  final String folder;

  /// Cartella valida: stessa regola di `isValidWebDavFolderName` del
  /// client WebDAV, duplicata qui per non importare il layer feature in
  /// core — le due devono restare allineate: nome singolo non vuoto, max
  /// 100 caratteri e 255 byte UTF-8, niente `.`/`..`, spazi ai bordi,
  /// punto finale (Windows
  /// lo rimuove in silenzio), slash, backslash, caratteri di controllo o
  /// controlli bidi/invisibili (spoofing visivo del nome). Un bundle con
  /// cartella non valida è corrotto e non viene mai usato.
  static bool isValidFolderName(String name) =>
      name.isNotEmpty &&
      name.length <= 100 &&
      utf8.encode(name).length <= 255 &&
      name != '.' &&
      name != '..' &&
      name.trim() == name &&
      !name.endsWith('.') &&
      !name.contains('/') &&
      !name.contains(r'\') &&
      name.runes.every(
        (r) =>
            r >= 0x20 &&
            r != 0x7f &&
            !(r >= 0x202a && r <= 0x202e) &&
            !(r >= 0x2066 && r <= 0x2069) &&
            r != 0x200e &&
            r != 0x200f &&
            r != 0xfeff,
      );

  bool get isUsable =>
      url.trim().isNotEmpty &&
      username.trim().isNotEmpty &&
      appPassword.trim().isNotEmpty &&
      (folder.trim().isEmpty || isValidFolderName(folder.trim()));

  /// Identità del trasporto per segmentazione stato e policy
  /// anti-mescolamento: URL canonico + username (design §9), serializzati
  /// come lista JSON così nessun delimitatore può creare collisioni tra
  /// coppie diverse. La cartella non ne fa parte: un cambio cartella sullo
  /// stesso account viene rilevato dal `vault_id` nel manifest.
  ///
  /// L'URL passa da [cleanServerUrl], la stessa canonicalizzazione usata
  /// per le richieste: host minuscolo senza punto finale, porta di default
  /// rimossa, slash duplicate/finali eliminate, IPv6 con parentesi. Un URL
  /// con userinfo, query o fragment viene RIFIUTATO ([ServerUrlException]),
  /// non ripulito in silenzio: identità e richieste devono coincidere.
  /// Oltre [cleanServerUrl], un host IPv6 viene ricompresso in forma
  /// canonica, così forma espansa e compressa dello stesso indirizzo hanno
  /// la stessa identità (cleanServerUrl da solo non le unifica).
  String get identityKey =>
      jsonEncode([canonicalIdentityUrl(url), username.trim()]);

  /// Forma canonica dell'URL per l'identità. Lancia [ServerUrlException]
  /// se l'URL non è un URL server valido.
  static String canonicalIdentityUrl(String raw) {
    // Canonicalizzazione, non autorizzazione: http fuori allowlist è
    // ammesso qui incondizionatamente, così l'identità è stabile
    // quando l'utente riattiva la restrizione (sessione conservata,
    // rete fermata dal gate). Chi autorizza la rete è solo il gate
    // del provider.
    final clean = cleanServerUrl(raw, allowHttpOutsideLocalAllowlist: true);
    final uri = Uri.parse(clean);
    if (!uri.host.contains(':')) return clean;
    final canonicalHost = _canonicalIpv6(uri.host);
    if (canonicalHost == null || canonicalHost == uri.host) return clean;
    return Uri(
      scheme: uri.scheme,
      host: canonicalHost,
      port: uri.hasPort ? uri.port : null,
      pathSegments: uri.pathSegments.isEmpty ? null : uri.pathSegments,
    ).toString();
  }

  /// IPv6 in forma compressa canonica (gruppi senza zeri leading, run di
  /// zeri più lunga — almeno 2 gruppi — compressa in `::`), o null se la
  /// forma non è un IPv6 valido (in quel caso resta la forma di
  /// [cleanServerUrl]). Accetta la coda IPv4 incorporata.
  static String? _canonicalIpv6(String host) {
    final halves = host.split('::');
    if (halves.length > 2) return null;

    List<int>? parseSide(String side, {required bool allowIpv4Tail}) {
      if (side.isEmpty) return const [];
      final parts = side.split(':');
      final groups = <int>[];
      for (var i = 0; i < parts.length; i++) {
        final part = parts[i];
        if (allowIpv4Tail && i == parts.length - 1 && part.contains('.')) {
          final octets = part.split('.');
          if (octets.length != 4) return null;
          final values = <int>[];
          for (final octet in octets) {
            final value = int.tryParse(octet);
            if (value == null || value < 0 || value > 255) return null;
            values.add(value);
          }
          groups.add((values[0] << 8) | values[1]);
          groups.add((values[2] << 8) | values[3]);
          continue;
        }
        if (part.isEmpty || part.length > 4) return null;
        final value = int.tryParse(part, radix: 16);
        if (value == null ||
            part.codeUnits.any(
              (unit) =>
                  !(unit >= 0x30 && unit <= 0x39) &&
                  !(unit >= 0x61 && unit <= 0x66),
            )) {
          return null;
        }
        groups.add(value);
      }
      return groups;
    }

    final List<int> groups;
    if (halves.length == 1) {
      final parsed = parseSide(host, allowIpv4Tail: true);
      if (parsed == null || parsed.length != 8) return null;
      groups = parsed;
    } else {
      final head = parseSide(halves[0], allowIpv4Tail: false);
      final tail = parseSide(halves[1], allowIpv4Tail: true);
      if (head == null || tail == null) return null;
      final missing = 8 - head.length - tail.length;
      if (missing < 1) return null;
      groups = [...head, ...List.filled(missing, 0), ...tail];
    }

    var bestStart = -1;
    var bestLength = 0;
    var runStart = -1;
    for (var i = 0; i <= groups.length; i++) {
      if (i < groups.length && groups[i] == 0) {
        if (runStart < 0) runStart = i;
      } else {
        if (runStart >= 0 && i - runStart > bestLength) {
          bestStart = runStart;
          bestLength = i - runStart;
        }
        runStart = -1;
      }
    }
    String hex(int group) => group.toRadixString(16);
    if (bestLength < 2) return groups.map(hex).join(':');
    final before = groups.sublist(0, bestStart).map(hex).join(':');
    final after = groups.sublist(bestStart + bestLength).map(hex).join(':');
    return '$before::$after';
  }

  /// Copia ripulita pronta per la scrittura: URL canonico via
  /// [cleanServerUrl] (lancia [ServerUrlException] su URL non valido:
  /// userinfo/query/fragment non vengono mai salvati), trim ovunque,
  /// cartella con default se vuota. La password viene solo trimmata ai
  /// bordi: gli spazi interni di raggruppamento Nextcloud vanno rimossi
  /// da chi raccoglie l'input, qui non si indovina.
  StoredWebDavCredentials normalized() {
    final cleanFolder = folder.trim();
    return StoredWebDavCredentials(
      // Come canonicalIdentityUrl: forma, non autorizzazione (il
      // salvataggio avviene solo dopo gate+anteprima del provider).
      url: cleanServerUrl(url, allowHttpOutsideLocalAllowlist: true),
      username: username.trim(),
      appPassword: appPassword.trim(),
      folder: cleanFolder.isEmpty ? defaultFolder : cleanFolder,
    );
  }

  Map<String, Object?> toJson() => {
    'v': 1,
    'url': url,
    'username': username,
    'app_password': appPassword,
    'folder': folder,
  };

  static StoredWebDavCredentials? fromJsonString(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      // Versione futura o assente: bundle non interpretabile da questa
      // versione, mai usato a metà. Il tipo conta: `1.0` (double) non è
      // la versione 1 scritta da [toJson], anche se `1.0 == 1` in Dart.
      final version = decoded['v'];
      if (version is! int || version != 1) return null;
      final url = decoded['url'];
      final username = decoded['username'];
      final appPassword = decoded['app_password'];
      final folder = decoded['folder'];
      if (url is! String || username is! String || appPassword is! String) {
        return null;
      }
      if (folder != null && folder is! String) return null;
      final credentials = StoredWebDavCredentials(
        url: url,
        username: username,
        appPassword: appPassword,
        folder: folder is String ? folder : defaultFolder,
      ).normalized();
      return credentials.isUsable ? credentials : null;
    } catch (_) {
      return null;
    }
  }

  /// Mai URL, username, cartella o password in un log: il path DAV contiene
  /// lo username e la password è un segreto riutilizzabile.
  @override
  String toString() => 'StoredWebDavCredentials(<redacted>)';
}

/// Descrizione di una chiave logica: nome corrente, nome usato dalle versioni
/// precedenti e regole di migrazione. Un'unica tabella evita che le liste di
/// chiavi da migrare, ripulire o cancellare divergano tra i metodi.
class _KeySpec {
  const _KeySpec(
    this.current,
    this.legacy, {
    required this.secret,
    this.fallback = false,
    this.clearOnLogout = true,
  });

  final String current;
  final String legacy;

  /// I segreti non vengono mai scritti nel fallback in chiaro.
  final bool secret;

  /// I valori non segreti possono essere migrati anche dal fallback.
  final bool fallback;

  /// `clearAuth` elimina questa chiave. L'URL del server resta per comodità.
  final bool clearOnLogout;
}

/// Service providing encrypted local storage for sensitive authentication tokens and credentials.
/// Uses Android Keystore + EncryptedSharedPreferences on Android,
/// Keychain on iOS/macOS, and Secret Service on Linux.
///
/// FALLBACK iOS/macOS (build NON firmate): le build distribuite come .ipa non
/// firmato (sideloading) o come .app macOS con firma ad-hoc non hanno un
/// certificato/provisioning profile dello sviluppatore. In quei casi il
/// Keychain può rifiutare le operazioni (es. errSecMissingEntitlement -34018):
/// senza rete di sicurezza l'accesso alla sync fallirebbe ad ogni avvio.
/// Se — e SOLO se — il Keychain solleva un errore su iOS/macOS, i valori
/// vengono quindi salvati in SharedPreferences (NON cifrato, ma comunque
/// confinato nella sandbox dell'app) — MA SOLO i valori non segreti (URL del
/// server, username, id utente). Il TOKEN di autenticazione non viene MAI
/// scritto in chiaro: se il Keychain non è disponibile resta solo in memoria
/// per la durata della sessione (all'avvio successivo serve un nuovo login).
/// Su tutte le altre piattaforme il comportamento è invariato: nessun
/// degrado silenzioso della sicurezza.
class SecureStorageService {
  static const _tokenKey = 'scripta_jwt_token';
  static const _refreshTokenKey = 'scripta_refresh_token';
  static const _serverUrlKey = 'scripta_server_url';
  static const _usernameKey = 'scripta_username';
  static const _userIdKey = 'scripta_user_id';

  /// Chiave unica della sessione atomica. Le chiavi separate sopra restano
  /// solo per leggere/migrare installazioni precedenti e per i test.
  static const _sessionKey = 'scripta_session_v1';

  /// Chiave unica del bundle credenziali WebDAV (URL+username+password app+
  /// cartella). Segreto: mai nel fallback in chiaro.
  static const _webDavKey = 'scripta_webdav_v1';

  // Chiavi usate dalle versioni precedenti (nome "inkflow"): vengono lette
  // una sola volta e rimosse dopo la copia.
  static const _legacyTokenKey = 'inkflow_jwt_token';
  static const _legacyRefreshTokenKey = 'inkflow_refresh_token';
  static const _legacyServerUrlKey = 'inkflow_server_url';
  static const _legacyUsernameKey = 'inkflow_username';
  static const _legacyUserIdKey = 'inkflow_user_id';
  static const _legacySessionKey = 'inkflow_session_v1';
  // WebDAV non esisteva nelle versioni "inkflow": la chiave legacy è un nome
  // mai usato, presente solo perché _KeySpec lo richiede. Deve restare
  // DIVERSA dalla corrente: con nomi uguali la migrazione cancellerebbe il
  // bundle appena letto.
  static const _legacyWebDavKey = 'inkflow_webdav_v1';

  static const _sessionKeys = _KeySpec(
    _sessionKey,
    _legacySessionKey,
    secret: true,
  );
  static const _tokenKeys = _KeySpec(_tokenKey, _legacyTokenKey, secret: true);
  static const _refreshTokenKeys = _KeySpec(
    _refreshTokenKey,
    _legacyRefreshTokenKey,
    secret: true,
  );
  static const _serverUrlKeys = _KeySpec(
    _serverUrlKey,
    _legacyServerUrlKey,
    secret: false,
    fallback: true,
    clearOnLogout: false,
  );
  static const _usernameKeys = _KeySpec(
    _usernameKey,
    _legacyUsernameKey,
    secret: false,
    fallback: true,
  );
  static const _userIdKeys = _KeySpec(
    _userIdKey,
    _legacyUserIdKey,
    secret: false,
    fallback: true,
  );

  /// Bundle WebDAV: segreto, niente fallback in chiaro, cancellato da
  /// `clearAuth` (disconnessione/cambio trasporto non devono lasciare una
  /// password app riutilizzabile sul dispositivo).
  static const _webDavKeys = _KeySpec(
    _webDavKey,
    _legacyWebDavKey,
    secret: true,
  );

  static const _allKeys = <_KeySpec>[
    _sessionKeys,
    _webDavKeys,
    _tokenKeys,
    _refreshTokenKeys,
    _serverUrlKeys,
    _usernameKeys,
    _userIdKeys,
  ];

  /// Chiavi che non devono mai restare nel fallback in chiaro.
  static Iterable<_KeySpec> get _secretKeys =>
      _allKeys.where((spec) => spec.secret);

  /// Tutto ciò che `clearAuth` elimina; l'URL del server resta per comodità.
  static Iterable<_KeySpec> get _clearedKeys =>
      _allKeys.where((spec) => spec.clearOnLogout);

  /// Chiavi separate che un bundle di sessione completo rende obsolete.
  static const _splitAuthKeys = <_KeySpec>[
    _tokenKeys,
    _refreshTokenKeys,
    _usernameKeys,
  ];

  final FlutterSecureStorage _storage;
  final bool? _fallbackEnabledOverride;
  final bool? _webDavMemoryFallbackOverride;

  bool _legacyMigrationDone = false;

  SecureStorageService([FlutterSecureStorage? storage])
    : _storage =
          storage ??
          const FlutterSecureStorage(
            aOptions: AndroidOptions(resetOnError: true),
            iOptions: IOSOptions(
              accessibility: KeychainAccessibility.first_unlock,
            ),
          ),
      _fallbackEnabledOverride = null,
      _webDavMemoryFallbackOverride = null;

  /// [webDavMemoryFallback] forza il comportamento "solo memoria" del
  /// bundle WebDAV indipendentemente dalla piattaforma (nei test su host
  /// Linux il fallback desktop sarebbe altrimenti sempre attivo).
  @visibleForTesting
  SecureStorageService.withFallback(
    FlutterSecureStorage storage, {
    required bool fallbackEnabled,
    bool? webDavMemoryFallback,
  }) : _storage = storage,
       _fallbackEnabledOverride = fallbackEnabled,
       _webDavMemoryFallbackOverride = webDavMemoryFallback;

  /// Prefisso delle chiavi usate SOLO dal fallback su SharedPreferences.
  static const _fallbackPrefix = AppConstants.prefSecureFallbackPrefix;

  static String _fallbackKey(String key) => '$_fallbackPrefix$key';

  /// Il fallback è attivo solo su iOS/macOS (vedi commento di classe).
  bool get _fallbackEnabled =>
      _fallbackEnabledOverride ?? (Platform.isIOS || Platform.isMacOS);

  /// Migra le chiavi del vecchio nome "inkflow" a "scripta".
  ///
  /// Il latch viene chiuso solo se TUTTE le chiavi sono state migrate: un
  /// errore transitorio del Keychain lascia la migrazione da riprovare alla
  /// chiamata successiva invece di bloccare per sempre la sessione legacy.
  Future<void> _ensureLegacyMigration() async {
    if (_legacyMigrationDone) return;
    if (await _migrateLegacyKeys()) _legacyMigrationDone = true;
  }

  Future<bool> _migrateLegacyKeys() async {
    var ok = true;
    for (final spec in _allKeys) {
      if (!await _migrateKey(spec)) ok = false;
    }

    // I vecchi segreti non devono restare nel fallback in chiaro, anche se
    // la migrazione della chiave sicura non è riuscita.
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final spec in _secretKeys) {
        await prefs.remove(_fallbackKey(spec.current));
        await prefs.remove(_fallbackKey(spec.legacy));
      }
    } catch (_) {
      ok = false;
    }
    return ok;
  }

  Future<bool> _migrateKey(_KeySpec spec) async {
    var ok = true;
    try {
      final legacy = await _storage.read(key: spec.legacy);
      if (legacy != null) {
        final current = await _storage.read(key: spec.current);
        if (current == null) {
          await _storage.write(key: spec.current, value: legacy);
        }
        // Rilegge prima di cancellare: se la scrittura non è stata
        // effettivamente persistita, la vecchia chiave resta l'unica copia
        // valida della sessione.
        final persisted = await _storage.read(key: spec.current);
        if (persisted == null) {
          ok = false;
        } else {
          await _storage.delete(key: spec.legacy);
        }
      }
    } catch (e) {
      debugPrint('SecureStorage: migrazione chiave legacy fallita ($e).');
      ok = false;
    }

    if (!spec.fallback) return ok;
    try {
      final prefs = await SharedPreferences.getInstance();
      final oldFallbackKey = _fallbackKey(spec.legacy);
      final legacy = prefs.getString(oldFallbackKey);
      if (legacy != null) {
        final newFallbackKey = _fallbackKey(spec.current);
        if (prefs.getString(newFallbackKey) == null) {
          await prefs.setString(newFallbackKey, legacy);
        }
        if (prefs.getString(newFallbackKey) == legacy) {
          await prefs.remove(oldFallbackKey);
        } else {
          ok = false;
        }
      }
    } catch (_) {
      ok = false;
    }
    return ok;
  }

  Future<void> _write(String key, String value) async {
    await _ensureLegacyMigration();
    try {
      await _storage.write(key: key, value: value);
    } catch (e) {
      if (!_fallbackEnabled) rethrow;
      debugPrint(
        'SecureStorage: Keychain non disponibile ($e), uso il fallback.',
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_fallbackKey(key), value);
    }
  }

  Future<String?> _read(String key) async {
    await _ensureLegacyMigration();
    try {
      final value = await _storage.read(key: key);
      if (value != null || !_fallbackEnabled) return value;
    } catch (e) {
      if (!_fallbackEnabled) rethrow;
      debugPrint(
        'SecureStorage: Keychain non disponibile ($e), uso il fallback.',
      );
    }
    // Keychain vuoto o non accessibile: controlla un eventuale valore salvato
    // dal fallback in una sessione precedente.
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_fallbackKey(key));
  }

  Future<void> _delete(String key) async {
    try {
      await _storage.delete(key: key);
    } catch (e) {
      if (!_fallbackEnabled) rethrow;
    }
    if (_fallbackEnabled) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_fallbackKey(key));
    }
  }

  /// Token tenuto SOLO in memoria quando il Keychain iOS/macOS rifiuta la
  /// scrittura (build non firmate). Mai persistito. È uno stato dell'istanza:
  /// due service (es. test o account diversi) non devono condividere token.
  String? _memoryOnlyToken;

  /// Stessa rete di sicurezza per il refresh token: senza Keychain resta
  /// valido solo per la sessione corrente.
  String? _memoryOnlyRefreshToken;

  /// Sessione completa tenuta in memoria quando il Keychain non è scrivibile:
  /// i token non finiscono MAI in SharedPreferences.
  StoredSession? _memoryOnlySession;

  /// Salva la sessione con UNA sola scrittura atomica. I token non usano mai
  /// il fallback in chiaro: se il Keychain non è disponibile restano solo in
  /// memoria per la sessione corrente.
  Future<void> saveSession(StoredSession session) async {
    if (!session.isUsable) {
      throw ArgumentError('sessione non valida: token, URL o userId mancanti');
    }
    await _ensureLegacyMigration();
    var stored = false;
    try {
      await _storage.write(
        key: _sessionKey,
        value: jsonEncode(session.toJson()),
      );
      stored = true;
      _memoryOnlySession = null;
      _memoryOnlyToken = null;
      _memoryOnlyRefreshToken = null;
    } catch (e) {
      if (!_fallbackEnabled) rethrow;
      debugPrint(
        'SecureStorage: Keychain non disponibile ($e): sessione solo in memoria.',
      );
      _memoryOnlySession = session;
      _memoryOnlyToken = session.token;
      _memoryOnlyRefreshToken = session.refreshToken;
      try {
        await _storage.delete(key: _sessionKey);
      } catch (_) {}
    }
    // Le vecchie chiavi separate non devono poter resuscitare una sessione
    // precedente dopo un logout o un downgrade. URL e userId restano: sono
    // non segreti e servono al riconoscimento degli account legacy. Il
    // vecchio bundle viene rimosso solo se il nuovo è stato scritto davvero.
    await _removeSplitAuthKeys(removeLegacyBundle: stored);
  }

  /// Elimina current+legacy per ogni spec senza fermarsi al primo errore.
  /// Restituisce il primo errore: i chiamanti decidono se propagarlo.
  Future<Object?> _deleteKeys(Iterable<_KeySpec> specs) async {
    Object? firstError;
    for (final spec in specs) {
      for (final key in [spec.current, spec.legacy]) {
        try {
          await _delete(key);
        } catch (e) {
          firstError ??= e;
        }
      }
    }
    return firstError;
  }

  Future<void> _removeSplitAuthKeys({required bool removeLegacyBundle}) async {
    await _deleteKeys(_splitAuthKeys);
    if (!removeLegacyBundle) return;
    try {
      await _delete(_legacySessionKey);
    } catch (_) {}
  }

  /// Legge la sessione atomica. Se non esiste, migra una tantum le chiavi
  /// separate delle versioni precedenti e la riscrive come bundle.
  Future<StoredSession?> getSession() async {
    await _ensureLegacyMigration();
    final memorySession = _memoryOnlySession;
    if (memorySession != null && memorySession.isUsable) return memorySession;

    String? raw;
    try {
      raw = await _storage.read(key: _sessionKey);
    } catch (e) {
      if (!_fallbackEnabled) rethrow;
      debugPrint(
        'SecureStorage: Keychain non disponibile ($e), uso il fallback.',
      );
      return _legacySession();
    }

    if (raw != null) {
      final parsed = StoredSession.fromJsonString(raw);
      if (parsed != null) return parsed;

      // Bundle presente ma illeggibile: NON si riattiva una sessione dalle
      // chiavi separate. Sono scritte in momenti diversi e la loro pulizia è
      // best-effort: potrebbero appartenere a un altro account (o a un altro
      // server) e resuscitare una sessione che l'utente ha già lasciato.
      // Meglio richiedere un nuovo login che autenticarsi con credenziali
      // stantie.
      //
      // Il bundle corrotto NON viene cancellato: resta come tombstone. Se la
      // pulizia delle chiavi separate fallisce (è best-effort), al prossimo
      // avvio senza bundle verrebbero migrate come sessione legacy. Finché il
      // bundle è presente, getSession entra sempre in questo ramo e richiede
      // un login; il primo saveSession riuscito lo sovrascrive.
      _memoryOnlySession = null;
      _memoryOnlyToken = null;
      _memoryOnlyRefreshToken = null;
      await _removeSplitAuthKeys(removeLegacyBundle: true);
      return null;
    }

    return _legacySession();
  }

  Future<StoredSession?> _legacySession() async {
    final token = await getAuthToken();
    if (token == null || token.isEmpty) return null;
    final session = StoredSession(
      token: token,
      refreshToken: await getRefreshToken() ?? '',
      serverUrl: await getServerUrl() ?? '',
      username: await getUsername() ?? '',
      userId: await getUserId() ?? '',
    );
    if (!session.isUsable) return null;
    // Migrazione best effort: se la scrittura fallisce la sessione resta
    // utilizzabile per questo avvio tramite le vecchie chiavi.
    try {
      await saveSession(session);
    } catch (_) {}
    return session;
  }

  /// Scrive un segreto nel Keychain. Se il Keychain rifiuta, lo tiene solo in
  /// memoria e prova a rimuovere un eventuale valore stantio rimasto lì.
  Future<void> _saveSecret({
    required String key,
    required String value,
    required String memoryLabel,
    required void Function(String?) setMemoryValue,
  }) async {
    try {
      await _storage.write(key: key, value: value);
      setMemoryValue(null);
    } catch (e) {
      if (!_fallbackEnabled) rethrow;
      debugPrint(
        'SecureStorage: Keychain non disponibile ($e): $memoryLabel solo in memoria.',
      );
      setMemoryValue(value);
      // Se il Keychain è tornato accessibile in lettura, al prossimo avvio
      // vincerebbe il vecchio valore rimasto lì: prova a rimuoverlo. Se anche
      // la delete fallisce, il valore in memoria resta comunque prioritario
      // per la sessione corrente.
      try {
        await _storage.delete(key: key);
      } catch (_) {}
    }
  }

  Future<void> saveAuthToken(String token) => _saveSecret(
    key: _tokenKey,
    value: token,
    memoryLabel: 'token',
    setMemoryValue: (value) => _memoryOnlyToken = value,
  );

  Future<String?> getAuthToken() async {
    await _ensureLegacyMigration();
    // Un token scritto in memoria è la sessione più recente: NON deve essere
    // scavalcato da un vecchio token rimasto nel Keychain quando la scrittura
    // era fallita.
    final memoryToken = _memoryOnlyToken;
    if (memoryToken != null && memoryToken.isNotEmpty) return memoryToken;
    // Versioni precedenti, in fallback, salvavano il token in chiaro in
    // SharedPreferences: se ne trovi uno lo elimina (login da rifare).
    if (_fallbackEnabled) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_fallbackKey(_tokenKeys.current));
      await prefs.remove(_fallbackKey(_tokenKeys.legacy));
    }
    try {
      final value = await _storage.read(key: _tokenKey);
      if (value != null) return value;
    } catch (e) {
      if (!_fallbackEnabled) rethrow;
    }
    return _fallbackEnabled ? _memoryOnlyToken : null;
  }

  Future<void> saveRefreshToken(String token) async {
    if (token.isEmpty) {
      await clearRefreshToken();
      return;
    }
    await _saveSecret(
      key: _refreshTokenKey,
      value: token,
      memoryLabel: 'refresh token',
      setMemoryValue: (value) => _memoryOnlyRefreshToken = value,
    );
  }

  Future<String?> getRefreshToken() async {
    await _ensureLegacyMigration();
    final memoryToken = _memoryOnlyRefreshToken;
    if (memoryToken != null && memoryToken.isNotEmpty) return memoryToken;
    try {
      final value = await _storage.read(key: _refreshTokenKey);
      if (value != null) return value;
    } catch (e) {
      if (!_fallbackEnabled) rethrow;
    }
    return _fallbackEnabled ? _memoryOnlyRefreshToken : null;
  }

  Future<void> clearRefreshToken() async {
    _memoryOnlyRefreshToken = null;
    await _delete(_refreshTokenKey);
  }

  Future<void> saveServerUrl(String url) => _write(_serverUrlKey, url.trim());

  Future<String?> getServerUrl() => _read(_serverUrlKey);

  Future<void> saveUsername(String username) =>
      _write(_usernameKey, username.trim());

  Future<String?> getUsername() => _read(_usernameKey);

  Future<void> saveUserId(String userId) => _write(_userIdKey, userId);

  Future<String?> getUserId() => _read(_userIdKey);

  /// Credenziali WebDAV tenute SOLO in memoria quando lo storage sicuro non
  /// è scrivibile: Keychain iOS/macOS rifiutato (build non firmate) oppure
  /// desktop senza Secret Service (Linux) / Credential Manager (Windows).
  /// Mai persistite in chiaro: all'avvio successivo serve ricollegare.
  StoredWebDavCredentials? _memoryOnlyWebDav;

  /// Un bundle WebDAV potrebbe esistere nello storage sicuro per quanto ne
  /// sa questa istanza: true dopo una scrittura/lettura riuscita, false
  /// solo quando è CERTO che non c'è (mai persistito, o cancellazione
  /// verificata), null finché non è stato accertato. Distingue "solo
  /// memoria, mai persistito" (un errore di delete è innocuo) da
  /// "potenzialmente persistito" (un errore di delete va propagato: una
  /// password app non deve restare sul dispositivo in silenzio).
  bool? _webDavPersisted;

  /// Vero se le credenziali WebDAV correnti vivono solo in memoria: la UI
  /// deve avvisare che alla chiusura dell'app andranno reinserite.
  bool get isWebDavCredentialsMemoryOnly => _memoryOnlyWebDav != null;

  static const _webDavProbeKey = 'scripta_webdav_storage_probe_v1';

  /// Probe di scrivibilità dello storage sicuro PRIMA del primo
  /// collegamento, senza segreti: scrive/rilegge/cancella un valore
  /// costante su una chiave dedicata (mai il bundle credenziali). True
  /// se un salvataggio ora finirebbe solo in memoria, così l'anteprima
  /// lo annuncia prima della conferma. Se la cancellazione del probe
  /// fallisce resta solo il valore costante, innocuo. Senza fallback
  /// memoria un errore di scrittura farà fallire il salvataggio vero:
  /// il probe restituisce false e l'errore emergerà al connect.
  Future<bool> probeWebDavCredentialsMemoryOnly() async {
    if (_memoryOnlyWebDav != null) return true;
    await _ensureLegacyMigration();
    try {
      await _storage.write(key: _webDavProbeKey, value: '1');
      final readBack = await _storage.read(key: _webDavProbeKey);
      try {
        await _storage.delete(key: _webDavProbeKey);
      } catch (_) {}
      return readBack != '1';
    } catch (_) {
      return _webDavMemoryFallback;
    }
  }

  /// Su desktop l'assenza del servizio segreti è una configurazione
  /// legittima (niente gnome-keyring/kwallet), non un errore da propagare:
  /// per il bundle WebDAV vale la stessa rete di sicurezza del fallback
  /// iOS/macOS, cioè solo memoria. La sessione backend mantiene il suo
  /// comportamento storico invariato.
  bool get _webDavMemoryFallback =>
      _webDavMemoryFallbackOverride ??
      (_fallbackEnabled || Platform.isLinux || Platform.isWindows);

  /// Cancella il bundle WebDAV dallo storage sicuro, chiave corrente e
  /// legacy. Se una delete fallisce ma la rilettura di ENTRAMBE le chiavi
  /// conferma che il bundle non c'è, l'errore è innocuo e viene assorbito;
  /// se una delle due chiavi contiene ancora un bundle (o non si riesce a
  /// verificarlo) l'errore viene propagato e [_webDavPersisted] riflette
  /// l'esito della verifica (true = bundle trovato, null = non verificato).
  Future<void> _deleteWebDavBundle() async {
    Object? firstError;
    for (final key in [_webDavKey, _legacyWebDavKey]) {
      try {
        await _storage.delete(key: key);
      } catch (e) {
        firstError ??= e;
      }
    }
    if (firstError == null) {
      _webDavPersisted = false;
      return;
    }
    var found = false;
    var unverified = false;
    for (final key in [_webDavKey, _legacyWebDavKey]) {
      try {
        if (await _storage.read(key: key) != null) found = true;
      } catch (_) {
        unverified = true;
      }
    }
    if (found) {
      _webDavPersisted = true;
      throw firstError;
    }
    if (unverified) {
      _webDavPersisted = null;
      throw firstError;
    }
    _webDavPersisted = false;
  }

  /// Cancella il bundle assorbendo l'errore SOLO se è certo che non era
  /// mai stato persistito ([knownNeverPersisted]) e la riverifica non ha
  /// trovato un bundle: se la rilettura lo trova, la certezza precedente
  /// era sbagliata e l'errore va propagato. Restituisce l'errore da
  /// propagare, o null se la cancellazione è riuscita o assorbibile.
  Future<Object?> _clearWebDavBundle({
    required bool knownNeverPersisted,
  }) async {
    try {
      await _deleteWebDavBundle();
      return null;
    } catch (e) {
      if (knownNeverPersisted && _webDavPersisted != true) {
        debugPrint(
          'SecureStorage: delete bundle WebDAV fallita ($e), ma non era '
          'mai stato persistito.',
        );
        _webDavPersisted = false;
        return null;
      }
      return e;
    }
  }

  /// Salva le credenziali WebDAV con UNA sola scrittura atomica. L'URL
  /// viene canonicalizzato con [cleanServerUrl]: userinfo, query o fragment
  /// lanciano [ServerUrlException] e non vengono mai salvati. Non tocca la
  /// sessione backend: il cambio trasporto è orchestrato dal provider
  /// (anteprima, conferme, wipe), che chiama esplicitamente
  /// [clearAuth]/[clearWebDavCredentials] quando la decisione è presa.
  ///
  /// Se lo storage sicuro non è scrivibile le credenziali restano solo in
  /// memoria (vedi [isWebDavCredentialsMemoryOnly]). Se però un vecchio
  /// bundle persistito non può essere rimosso, lancia [StateError]: le
  /// nuove credenziali sono attive in memoria, ma al riavvio quelle vecchie
  /// potrebbero riemergere, e questo non deve accadere in silenzio.
  Future<void> saveWebDavCredentials(
    StoredWebDavCredentials credentials,
  ) async {
    if (!credentials.isUsable) {
      throw ArgumentError(
        'credenziali WebDAV non valide: URL, username, password o cartella',
      );
    }
    final clean = credentials.normalized();
    await _ensureLegacyMigration();
    try {
      await _storage.write(key: _webDavKey, value: jsonEncode(clean.toJson()));
      _memoryOnlyWebDav = null;
      _webDavPersisted = true;
    } catch (e) {
      if (!_webDavMemoryFallback) rethrow;
      debugPrint(
        'SecureStorage: storage sicuro non disponibile ($e): '
        'credenziali WebDAV solo in memoria.',
      );
      _memoryOnlyWebDav = clean;
      // Un vecchio bundle rimasto nello storage non deve resuscitare al
      // prossimo avvio scavalcando queste credenziali. Se non si riesce a
      // rimuoverlo (o a verificare che non ci sia), segnala invece di
      // fingere che sia tutto a posto.
      try {
        await _deleteWebDavBundle();
      } catch (_) {
        throw StateError(
          'credenziali WebDAV attive solo in memoria, ma un vecchio bundle '
          'persistito non è stato rimosso: potrebbe riemergere al riavvio',
        );
      }
    }
  }

  /// Legge le credenziali WebDAV. Bundle assente o illeggibile = null
  /// (ricollegare), mai un'eccezione per dati corrotti.
  Future<StoredWebDavCredentials?> getWebDavCredentials() async {
    await _ensureLegacyMigration();
    final memory = _memoryOnlyWebDav;
    if (memory != null && memory.isUsable) return memory;
    try {
      final raw = await _storage.read(key: _webDavKey);
      _webDavPersisted = raw != null;
      return StoredWebDavCredentials.fromJsonString(raw);
    } catch (e) {
      if (!_webDavMemoryFallback) rethrow;
      debugPrint(
        'SecureStorage: storage sicuro non disponibile ($e): '
        'credenziali WebDAV solo in memoria.',
      );
      return _memoryOnlyWebDav;
    }
  }

  /// Cancella SOLO le credenziali WebDAV (disconnessione o cambio
  /// trasporto), senza toccare la sessione backend.
  ///
  /// Se il bundle era solo in memoria e mai persistito, un errore di
  /// delete è innocuo e viene assorbito. Se un bundle potrebbe essere
  /// persistito (anche su Linux/Windows senza servizio segreti) e la
  /// cancellazione fallisce senza poter verificare l'assenza, l'errore
  /// viene propagato: la disconnessione non deve sembrare riuscita mentre
  /// una password app resta sul dispositivo.
  Future<void> clearWebDavCredentials() async {
    await _ensureLegacyMigration();
    final knownNeverPersisted = _webDavPersisted == false;
    _memoryOnlyWebDav = null;
    final error = await _clearWebDavBundle(
      knownNeverPersisted: knownNeverPersisted,
    );
    if (_fallbackEnabled) {
      // Difesa in profondità: il bundle non viene mai scritto nel fallback,
      // ma una copia in chiaro non deve sopravvivere alla disconnessione,
      // anche quando la delete sicura fallisce e l'errore viene propagato.
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_fallbackKey(_webDavKey));
      await prefs.remove(_fallbackKey(_legacyWebDavKey));
    }
    if (error != null) throw error;
  }

  /// Logout/disconnessione completa: cancella sessione, token, identità e
  /// bundle WebDAV (l'URL del server resta per comodità).
  ///
  /// Il bundle WebDAV segue la stessa semantica di
  /// [clearWebDavCredentials], anche nel fallback iOS/macOS: lì le delete
  /// delle altre chiavi assorbono l'errore del Keychain (valori solo in
  /// memoria/fallback già rimossi), ma una password app potenzialmente
  /// persistita non deve restare sul dispositivo in silenzio — se la
  /// delete fallisce e la riverifica trova il bundle o non può
  /// verificarne l'assenza, l'errore viene propagato dopo aver comunque
  /// tentato la pulizia di tutto il resto.
  /// [includeWebDav] falso = chiudi solo la sessione backend: un
  /// bundle WebDAV inattivo (cambio trasporto non completato) non deve
  /// sparire per un 401/logout backend, e viceversa il collegamento
  /// WebDAV chiude il backend senza toccare il nuovo bundle.
  Future<void> clearAuth({bool includeWebDav = true}) async {
    await _ensureLegacyMigration();
    final knownNeverPersisted = _webDavPersisted == false;
    _memoryOnlyToken = null;
    _memoryOnlyRefreshToken = null;
    _memoryOnlySession = null;
    Object? firstError;
    if (includeWebDav) {
      _memoryOnlyWebDav = null;
      firstError = await _clearWebDavBundle(
        knownNeverPersisted: knownNeverPersisted,
      );
    }
    // Valutata sempre, anche con errore WebDAV già presente: `??=` con
    // await a destra cortocircuiterebbe e salterebbe la pulizia.
    final otherError = await _deleteKeys(
      _clearedKeys.where((spec) => !identical(spec, _webDavKeys)),
    );
    // _clearedKeys include il bundle WebDAV solo via _webDavKeys,
    // escluso qui e gestito sopra secondo [includeWebDav].
    firstError ??= otherError;
    if (includeWebDav && _fallbackEnabled) {
      // Come in clearWebDavCredentials: nessuna copia in chiaro del bundle
      // deve sopravvivere, anche se la delete sicura è fallita.
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_fallbackKey(_webDavKey));
      await prefs.remove(_fallbackKey(_legacyWebDavKey));
    }
    if (firstError != null) throw firstError;
  }
}
