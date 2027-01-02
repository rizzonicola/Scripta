import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;
import 'dart:typed_data';
import 'dart:ui' show Locale;

import 'package:flutter/foundation.dart' show compute;
import 'package:http/http.dart' as http;

import '../models/sync_models.dart';
import '../../../core/constants/app_constants.dart';
import '../../../core/l10n/app_localizations.dart';
import '../../../core/utils/http_guard.dart';
import '../../../core/utils/server_url.dart';

class SyncApiException implements Exception {
  /// Codice locale (mai del server) per un URL rifiutato da
  /// [cleanServerUrl] prima di qualsiasi richiesta: distingue il
  /// 400 di configurazione da un vero 400 del server, così la UI
  /// mostra il messaggio URL e non un errore server.
  static const String invalidServerUrlCode = 'invalid_server_url';

  /// Codice locale per http fuori dall'allowlist locale rifiutato
  /// perché la restrizione è attiva (anche riattivata a metà giro):
  /// distinto da [invalidServerUrlCode], così il provider riporta il
  /// motivo dello switch e non "URL non valido". Nessuna richiesta è
  /// partita.
  static const String httpBlockedBySettingCode = 'http_blocked_by_setting';

  final int? statusCode;
  final String message;

  /// Codice stabile restituito dal server (es. `account_blocked`,
  /// `rate_limited`). Permette di distinguere casi diversi con lo stesso
  /// status HTTP senza interpretare il testo del messaggio.
  final String? code;

  /// Valorizzato solo per HTTP 422: i record rifiutati dal server. Il batch è
  /// stato annullato per intero e il cursore NON deve avanzare.
  final List<SyncRejectedItem> rejected;

  /// Valorizzato per HTTP 429/503 quando il server indica `Retry-After`
  /// (secondi): il ritentativo non deve partire prima (Y-11).
  final Duration? retryAfter;

  const SyncApiException(
    this.message, [
    this.statusCode,
    this.rejected = const [],
    this.code,
  ]) : retryAfter = null;

  const SyncApiException.withRetryAfter(
    this.message,
    this.statusCode,
    this.retryAfter, {
    this.code,
  }) : rejected = const [];

  @override
  String toString() =>
      'SyncApiException: $message${statusCode != null ? ' (Status: $statusCode)' : ''}'
      '${code != null ? ' [$code]' : ''}';
}

/// Limiti di tempo del round di sync (Y-05). Prima c'era un solo `timeout(30 s)`
/// sull'intera richiesta: su una rete lenta ma VIVA (profilo «Edge»,
/// 400 kbit/s) un upload di qualche megabyte superava i 30 s, veniva
/// interrotto e ripartiva da zero, senza mai finire. Ora conta il PROGRESSO,
/// non la durata: finché passano byte (in su o in giù) la sync continua.
class SyncTimeouts {
  /// Dal via alla ricezione del primo blocco: connessione (TCP/TLS) inclusa.
  final Duration connect;

  /// Massimo silenzio ammesso mentre si inviano o si ricevono dati.
  final Duration idle;

  /// Dopo l'invio completo, attesa della risposta del server (elabora il
  /// batch in una transazione).
  final Duration serverWait;

  /// Tetto assoluto dell'intero round: oltre, anche una sync «viva» si ferma.
  final Duration total;

  const SyncTimeouts({
    this.connect = const Duration(seconds: 30),
    this.idle = const Duration(seconds: 20),
    this.serverWait = const Duration(seconds: 30),
    this.total = const Duration(minutes: 5),
  });
}

/// Richiesta con corpo in memoria inviata a blocchi, che segnala i progressi.
/// `onChunk` scatta quando il client HTTP ha consumato il blocco precedente
/// (cioè è passato sul socket, con il suo backpressure): è il segnale che
/// l'upload sta avanzando. `onUploaded` scatta a invio completato.
class _ProgressRequest extends http.BaseRequest {
  _ProgressRequest(
    super.method,
    super.url,
    this._bytes, {
    required this.onChunk,
    required this.onUploaded,
  }) {
    contentLength = _bytes.length;
  }

  static const int chunkSize = 16 * 1024;

  final Uint8List _bytes;
  final void Function() onChunk;
  final void Function() onUploaded;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_chunks());
  }

  Stream<List<int>> _chunks() async* {
    onChunk();
    for (var offset = 0; offset < _bytes.length; offset += chunkSize) {
      final end = min(offset + chunkSize, _bytes.length);
      yield Uint8List.sublistView(_bytes, offset, end);
      onChunk();
    }
    onUploaded();
  }
}

/// HTTP Service communicating with notes-server Go REST API.
class SyncApiService {
  final http.Client _client;
  final bool _ownsClient;
  final SyncTimeouts _timeouts;
  bool _isClosed = false;
  final AppLocalizations Function() _localizations;

  /// Opt-in http fuori dall'allowlist locale (restrizione
  /// disattivata), letto a ogni richiesta dallo stato corrente
  /// (default: restrizione attiva). Riattivare la restrizione a
  /// metà giro ferma le nuove richieste con
  /// [SyncApiException.httpBlockedBySettingCode]; l'autorizzazione
  /// di rete resta il gate unico del provider prima di ogni giro.
  final bool Function() _allowHttpOutsideLocalAllowlist;

  SyncApiService([
    http.Client? client,
    SyncTimeouts timeouts = const SyncTimeouts(),
    bool Function()? allowHttpOutsideLocalAllowlist,
  ]) : this._(client, timeouts, null, allowHttpOutsideLocalAllowlist);

  SyncApiService.withLocalizations({
    http.Client? client,
    SyncTimeouts timeouts = const SyncTimeouts(),
    required AppLocalizations Function() localizations,
    bool Function()? allowHttpOutsideLocalAllowlist,
  }) : this._(client, timeouts, localizations, allowHttpOutsideLocalAllowlist);

  SyncApiService._(
    http.Client? client,
    SyncTimeouts timeouts,
    AppLocalizations Function()? localizations,
    bool Function()? allowHttpOutsideLocalAllowlist,
  ) : _ownsClient = client == null,
      _client = client ?? http.Client(),
      _timeouts = timeouts,
      _allowHttpOutsideLocalAllowlist =
          allowHttpOutsideLocalAllowlist ?? (() => false),
      _localizations =
          localizations ?? (() => lookupAppLocalizations(const Locale('it')));

  AppLocalizations get _l10n => _localizations();

  /// Releases the HTTP transport only when this service created it.
  /// Injected clients remain owned by the caller and are never closed here.
  void close() {
    if (!_ownsClient || _isClosed) return;
    _isClosed = true;
    _client.close();
  }

  /// Identificativo dell'app inviato nell'header `X-Scripta-Client`. Il server
  /// lo usa SOLO nei log (non cambia nessun comportamento). Tenere allineato
  /// alla versione in pubspec.yaml.
  static const String clientHeaderValue = 'scripta/${AppConstants.appVersion}';

  static const Duration _authTimeout = Duration(seconds: 10);
  static const Duration _settingsTimeout = Duration(seconds: 10);
  static const Duration _logoutTimeout = Duration(seconds: 5);

  /// Header comuni a tutti gli endpoint, incluso `logout`: il client header è
  /// solo diagnostica lato server, non un dato di autenticazione, quindi non
  /// c'è motivo di ometterlo su un endpoint e inviarlo sugli altri.
  static Map<String, String> _headers({String? token, String? contentType}) {
    final headers = <String, String>{'X-Scripta-Client': clientHeaderValue};
    if (token != null) headers['Authorization'] = 'Bearer $token';
    if (contentType != null) headers['Content-Type'] = contentType;
    return headers;
  }

  String get connectionErrorMessage => _l10n.syncErrorConnection;
  String get connectionErrorHintMessage => _l10n.syncErrorConnectionHint;
  String get localNetworkPermissionMessage =>
      _l10n.syncErrorLocalNetworkPermission;
  String get httpBlockedBySettingMessage => _l10n.syncErrorHttpBlockedBySetting;

  /// Messaggio localizzato per un URL rifiutato da [cleanServerUrl].
  String invalidServerUrlMessage(ServerUrlProblem problem) => switch (problem) {
    ServerUrlProblem.scheme => _l10n.syncErrorUrlScheme,
    ServerUrlProblem.components => _l10n.syncErrorUrlComponents,
    ServerUrlProblem.insecure => _l10n.syncErrorUrlInsecure,
  };
  String get invalidServerResponseMessage => _l10n.syncErrorInvalidResponse;
  String get invalidServerResponseShortMessage =>
      _l10n.syncErrorInvalidResponseShort;

  /// Legge `Retry-After` espresso in secondi. Altri formati (data HTTP) o
  /// valori non validi/negativi: nessuna indicazione (null).
  static Duration? parseRetryAfter(String? raw) {
    if (raw == null) return null;
    final seconds = int.tryParse(raw.trim());
    if (seconds == null || seconds < 0) return null;
    return Duration(seconds: seconds);
  }

  /// Testo del corpo di una risposta, SEMPRE come UTF-8 (Y-02). Il pacchetto
  /// http, senza `charset` nel Content-Type, decodifica `response.body` con la
  /// codifica di default (Latin-1): per il JSON del server (UTF-8) accenti,
  /// frecce ed emoji diventerebbero mojibake. Se il corpo non fosse UTF-8
  /// valido si ripiega sul comportamento precedente, invece di fallire.
  static String bodyText(http.Response response) {
    try {
      return utf8.decode(response.bodyBytes);
    } on FormatException {
      return response.body;
    }
  }

  /// Dimensione (in caratteri) da cui la (de)serializzazione JSON di un round
  /// di sync passa a un isolate. Sotto soglia il lavoro è trascurabile e
  /// avviare un isolate costerebbe di più; sopra (prima sync di un archivio
  /// importante, migliaia di note) decodifica e codifica sul thread della UI
  /// la facevano scattare per centinaia di millisecondi.
  static const int isolateJsonThreshold = 128 * 1024;

  /// Tetto sul corpo della risposta di sync. Il server rimanda l'eco del batch
  /// e le modifiche remote: senza un limite una risposta arbitraria (o un
  /// server compromesso) potrebbe esaurire la RAM del dispositivo. 64 MiB è
  /// il tetto predefinito che il server applica al body in ingresso.
  static const int maxSyncResponseBytes = 64 * 1024 * 1024;

  // Funzioni statiche (quindi utilizzabili da `compute`): lavorano solo su
  // stringhe e DTO puri, mai su oggetti Flutter.
  static SyncResponse _parseSyncResponse(String body) =>
      SyncResponse.fromJson(json.decode(body) as Map<String, dynamic>);

  static String _encodeSyncRequest(SyncRequest request) =>
      json.encode(request.toJson());

  /// Decodifica la risposta di sync, in un isolate se è voluminosa. Gli
  /// errori (JSON non valido) arrivano al chiamante come prima.
  Future<SyncResponse> _decodeSyncResponse(http.Response response) async {
    final body = bodyText(response);
    try {
      if (body.length < isolateJsonThreshold) {
        return _parseSyncResponse(body);
      }
      return await compute(_parseSyncResponse, body);
    } catch (_) {
      // Un 200 con JSON malformato non è un problema di rete: ritentare la
      // stessa richiesta non può migliorare nulla. 502 = risposta del server
      // non valida (e NON transitoria, vedi SyncNotifier).
      throw SyncApiException(invalidServerResponseMessage, 502);
    }
  }

  /// Serializza la richiesta di sync, in un isolate se il contenuto delle note
  /// da inviare è voluminoso.
  Future<String> _encodeSyncBody(SyncRequest request) {
    var contentChars = 0;
    for (final note in request.notes) {
      contentChars += note.content.length;
    }
    if (contentChars < isolateJsonThreshold) {
      return Future.sync(() => _encodeSyncRequest(request));
    }
    return compute(_encodeSyncRequest, request);
  }

  /// Messaggio per un redirect rifiutato (SEC-01): i redirect non vengono
  /// mai seguiti, perché potrebbero portare credenziali e note verso
  /// un'altra origine o in chiaro. Di solito significa URL del server o
  /// proxy da correggere (es. schema/host/percorso sbagliati).
  static const String redirectRefusedMessage =
      'Il server ha risposto con un redirect, che non viene seguito per '
      'sicurezza: verifica l\'URL del server e la configurazione del proxy.';

  /// Invia una richiesta con le guardie di trasporto (SEC-01/SEC-02):
  /// nessun redirect seguito, tetto sui byte del corpo (256 KiB, errori
  /// troncati a 64 KiB) e scadenza che interrompe davvero la lettura.
  /// [TimeoutException] e gli errori di trasporto restano tali, così i
  /// chiamanti mantengono la loro classificazione.
  Future<http.Response> _send(
    http.BaseRequest request, {
    required Duration timeout,
    bool discardBody = false,
  }) async {
    try {
      return await guardedSend(
        _client,
        request,
        timeout: timeout,
        discardBody: discardBody,
      );
    } on HttpRedirectException catch (e) {
      throw SyncApiException(
        redirectRefusedMessage,
        e.statusCode,
        const [],
        'redirect_refused',
      );
    } on HttpBodyTooLargeException {
      throw SyncApiException(
        invalidServerResponseMessage,
        502,
        const [],
        'response_too_large',
      );
    }
  }

  static http.Request _request(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    String? body,
  }) {
    final request = http.Request(method, uri);
    if (headers != null) request.headers.addAll(headers);
    if (body != null) request.body = body;
    return request;
  }

  String _cleanUrl(String baseUrl) {
    try {
      return cleanServerUrl(
        baseUrl,
        allowHttpOutsideLocalAllowlist: _allowHttpOutsideLocalAllowlist(),
      );
    } on ServerUrlException catch (e) {
      // Rifiuto solo per restrizione attiva (forma valida fuori
      // allowlist): motivo tipizzato dello switch, non URL invalido.
      // Ambiguo/invalido resta invalidServerUrl anche a restrizione
      // spenta.
      final blockedBySetting =
          e.problem == ServerUrlProblem.insecure &&
          isValidHttpOutsideLocalAllowlistUrl(baseUrl);
      throw SyncApiException(
        blockedBySetting
            ? httpBlockedBySettingMessage
            : invalidServerUrlMessage(e.problem),
        400,
        const [],
        blockedBySetting
            ? SyncApiException.httpBlockedBySettingCode
            : SyncApiException.invalidServerUrlCode,
      );
    }
  }

  /// Pings the server health endpoint
  Future<bool> checkHealth(String baseUrl) async {
    try {
      final clean = _cleanUrl(baseUrl); // URL non valido -> catch -> false
      final uri = Uri.parse('$clean/healthz');
      // Il corpo non serve: non viene accumulato (SEC-02) e un redirect
      // conta come server non raggiungibile all'URL configurato.
      final response = await _send(
        _request('GET', uri),
        timeout: const Duration(seconds: 4),
        discardBody: true,
      );
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Valida i campi minimi di una risposta di autenticazione. Un 200 con
  /// token vuoto o identità mancante non deve mai diventare una sessione
  /// "autenticata" nello storage.
  void _validateAuthResponse(
    LoginResponseDto dto, {
    required bool requireRefreshToken,
  }) {
    if (dto.token.trim().isEmpty ||
        dto.userId.trim().isEmpty ||
        dto.username.trim().isEmpty ||
        dto.expiresAt <= 0) {
      throw SyncApiException(invalidServerResponseMessage, 502);
    }
    if (requireRefreshToken && dto.refreshToken.trim().isEmpty) {
      throw SyncApiException(invalidServerResponseMessage, 502);
    }
  }

  /// Esegue una POST di autenticazione e traduce i soli errori di trasporto in
  /// [SyncApiException]. Gli status HTTP restano al chiamante, che distingue
  /// login e refresh.
  Future<http.Response> _postAuth(
    Uri uri,
    Map<String, dynamic> payload, {
    required String timeoutMessage,
  }) async {
    try {
      return await _send(
        _request(
          'POST',
          uri,
          headers: _headers(contentType: 'application/json'),
          body: json.encode(payload),
        ),
        timeout: _authTimeout,
      );
    } on SyncApiException {
      // Redirect rifiutato / corpo oltre il tetto: errore esplicito, non
      // un generico problema di connessione.
      rethrow;
    } on TimeoutException {
      throw SyncApiException(timeoutMessage);
    } on Exception {
      // SocketException, ClientException, TLS...: la richiesta non ha prodotto
      // una risposta HTTP. Non esporre dettagli potenzialmente sensibili.
      throw SyncApiException(connectionErrorMessage);
    }
  }

  /// Decodifica e valida una risposta 200 di login/refresh. Un JSON malformato
  /// o un token mancante diventano un 502 non transitorio.
  LoginResponseDto _parseAuthResponse(
    http.Response response, {
    required bool requireRefreshToken,
  }) {
    try {
      final decoded = json.decode(bodyText(response)) as Map<String, dynamic>;
      final dto = LoginResponseDto.fromJson(decoded);
      _validateAuthResponse(dto, requireRefreshToken: requireRefreshToken);
      return dto;
    } catch (_) {
      throw SyncApiException(invalidServerResponseMessage, 502);
    }
  }

  /// Authenticates user and returns JWT credentials
  Future<LoginResponseDto> login({
    required String baseUrl,
    required String username,
    required String password,
  }) async {
    final clean = _cleanUrl(baseUrl);
    final uri = Uri.parse('$clean/api/v1/auth/login');

    final response = await _postAuth(
      uri,
      {'username': username, 'password': password},
      // Il chiamante distingue un timeout da una risposta HTTP: senza status
      // code il login può ritentare dentro il proprio budget.
      timeoutMessage: _l10n.syncErrorAuthTimeout,
    );

    if (response.statusCode == 200) {
      return _parseAuthResponse(response, requireRefreshToken: false);
    }

    final body = bodyText(response);
    final message = _extractError(body, _l10n.syncErrorAuth);
    final code = _extractErrorCode(body);
    if (response.statusCode == 401) {
      throw SyncApiException(
        _l10n.syncErrorInvalidCredentials,
        401,
        const [],
        code ?? 'invalid_credentials',
      );
    }
    if (response.statusCode == 403 && code == 'account_blocked') {
      throw SyncApiException(
        _l10n.syncErrorAccountBlocked,
        403,
        const [],
        'account_blocked',
      );
    }
    if (response.statusCode == 429) {
      throw SyncApiException.withRetryAfter(
        _l10n.syncErrorTooManyAttempts,
        response.statusCode,
        parseRetryAfter(response.headers['retry-after']) ??
            const Duration(seconds: 5),
        code: code ?? 'rate_limited',
      );
    }
    if (response.statusCode == 503) {
      final retryAfter = parseRetryAfter(response.headers['retry-after']);
      if (retryAfter != null) {
        throw SyncApiException.withRetryAfter(
          message,
          response.statusCode,
          retryAfter,
          code: code ?? 'service_unavailable',
        );
      }
    }
    throw SyncApiException(message, response.statusCode, const [], code);
  }

  /// Rinnova la sessione con il refresh token (POST /api/v1/auth/refresh).
  /// Il server ruota il token: la risposta contiene sia il nuovo access token
  /// sia il nuovo refresh token.
  Future<LoginResponseDto> refresh({
    required String baseUrl,
    required String refreshToken,
  }) async {
    final clean = _cleanUrl(baseUrl);
    final uri = Uri.parse('$clean/api/v1/auth/refresh');

    final response = await _postAuth(uri, {
      'refresh_token': refreshToken,
    }, timeoutMessage: _l10n.syncErrorRefreshTimeout);

    if (response.statusCode == 200) {
      return _parseAuthResponse(response, requireRefreshToken: true);
    }
    throw _apiError(response, _l10n.syncErrorRefreshFailed);
  }

  /// Revoca lato server il token corrente (POST /api/v1/auth/logout). Se
  /// [refreshToken] è presente, revoca anche la famiglia del dispositivo.
  /// Best effort: un errore di rete non deve impedire il logout locale,
  /// quindi non lancia mai.
  Future<void> logout({
    required String baseUrl,
    required String token,
    String? refreshToken,
  }) async {
    try {
      final clean = _cleanUrl(baseUrl);
      final hasRefresh = refreshToken != null && refreshToken.isNotEmpty;
      await _send(
        _request(
          'POST',
          Uri.parse('$clean/api/v1/auth/logout'),
          headers: _headers(
            token: token,
            contentType: hasRefresh ? 'application/json' : null,
          ),
          body: hasRefresh
              ? json.encode({'refresh_token': refreshToken})
              : null,
        ),
        timeout: _logoutTimeout,
        discardBody: true,
      );
    } catch (_) {
      // Ignorato: il token verrà comunque scartato localmente.
    }
  }

  /// Revoca tutte le sessioni dell'utente (POST /api/v1/auth/logout-all).
  /// Restituisce false su errore, così il chiamante può comunque chiudere la
  /// sessione locale e mostrare un avviso.
  Future<bool> logoutAll({
    required String baseUrl,
    required String token,
  }) async {
    try {
      final clean = _cleanUrl(baseUrl);
      final response = await _send(
        _request(
          'POST',
          Uri.parse('$clean/api/v1/auth/logout-all'),
          headers: _headers(token: token),
        ),
        timeout: _authTimeout,
        discardBody: true,
      );
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Fetches remote user preferences
  Future<UserSettingsDto> getUserSettings({
    required String baseUrl,
    required String token,
  }) async {
    final clean = _cleanUrl(baseUrl);
    final uri = Uri.parse('$clean/api/v1/user/settings');

    final response = await _send(
      _request(
        'GET',
        uri,
        headers: _headers(token: token, contentType: 'application/json'),
      ),
      timeout: _settingsTimeout,
    );

    if (response.statusCode == 200) {
      final decoded = json.decode(bodyText(response)) as Map<String, dynamic>;
      return UserSettingsDto.fromJson(decoded);
    }
    throw _apiError(response, _l10n.syncErrorSettingsDownload);
  }

  /// Updates remote user preferences
  Future<UserSettingsDto> updateUserSettings({
    required String baseUrl,
    required String token,
    required UserSettingsDto settings,
  }) async {
    final clean = _cleanUrl(baseUrl);
    final uri = Uri.parse('$clean/api/v1/user/settings');

    final response = await _send(
      _request(
        'PUT',
        uri,
        headers: _headers(token: token, contentType: 'application/json'),
        body: json.encode(settings.toJson()),
      ),
      timeout: _settingsTimeout,
    );

    if (response.statusCode == 200) {
      final decoded = json.decode(bodyText(response)) as Map<String, dynamic>;
      return UserSettingsDto.fromJson(decoded);
    }
    throw _apiError(response, _l10n.syncErrorSettingsUpdate);
  }

  /// Esegue un round di sync Delta Sync Push/Pull con risoluzione dei
  /// conflitti Last-Write-Wins, speculare a `SyncHandler.Sync` nel backend:
  /// invia tutte le cartelle/note modificate localmente dall'ultimo cursore
  /// [lastSyncedAt] e riceve indietro tutto ciò che è cambiato (da altri
  /// dispositivi, o come esito del conflitto sulle stesse entità appena
  /// inviate) più il nuovo cursore da salvare per il round successivo.
  Future<SyncResponse> sync({
    required String baseUrl,
    required String token,
    required int lastSyncedAt,
    required List<FolderChangeDto> folders,
    required List<NoteChangeDto> notes,
    OrderingPush? ordering,
    // Opt-in allegati (contratto attachments-v1 §3.1): null = nessun cambio
    // di comportamento; lista (anche vuota) = chiave `attachments` inviata.
    List<AttachmentChangeDto>? attachments,
  }) async {
    final clean = _cleanUrl(baseUrl);
    final uri = Uri.parse('$clean/api/v1/sync');

    final payload = SyncRequest(
      lastSyncedAt: lastSyncedAt,
      folders: folders,
      notes: notes,
      ordering: ordering,
      attachments: attachments,
    );
    final requestBody = await _encodeSyncBody(payload);
    // Riverifica subito prima dell'invio: la serializzazione di un
    // payload voluminoso passa da un isolate (await lungo), e
    // riattivare la restrizione in quella finestra deve fermare
    // questa richiesta, non solo le successive. _cleanUrl rilegge
    // il callback corrente e lancia il motivo tipizzato dello
    // switch; la forma normalizzata non cambia.
    _cleanUrl(baseUrl);

    final response = await _postWithProgressTimeout(
      uri,
      _headers(
        token: token,
        // charset esplicito: è ciò che `http.post(body: String)` inviava già.
        contentType: 'application/json; charset=utf-8',
      ),
      const Utf8Encoder().convert(requestBody),
    );

    if (response.statusCode == 200) {
      return _decodeSyncResponse(response);
    } else if (response.statusCode == 401) {
      final body = bodyText(response);
      throw SyncApiException(
        _l10n.syncErrorSessionExpired,
        401,
        const [],
        _extractErrorCode(body) ?? 'unauthorized',
      );
    } else if (response.statusCode == 403) {
      final body = bodyText(response);
      final code = _extractErrorCode(body);
      if (code == 'account_blocked') {
        throw SyncApiException(
          _l10n.syncErrorAccountBlocked,
          403,
          const [],
          'account_blocked',
        );
      }
      throw SyncApiException(
        _extractError(body, _l10n.syncErrorForbidden),
        403,
        const [],
        code,
      );
    } else if (response.statusCode == 429) {
      final body = bodyText(response);
      throw SyncApiException.withRetryAfter(
        _l10n.syncErrorRateLimited,
        response.statusCode,
        parseRetryAfter(response.headers['retry-after']) ??
            const Duration(seconds: 1),
        code: _extractErrorCode(body) ?? 'rate_limited',
      );
    } else if (response.statusCode == 503) {
      throw SyncApiException.withRetryAfter(
        _l10n.syncErrorServerBusy,
        503,
        parseRetryAfter(response.headers['retry-after']),
        code: 'service_unavailable',
      );
    } else if (response.statusCode == 422) {
      // Record rifiutati: il server ha annullato l'intero batch.
      var rejected = <SyncRejectedItem>[];
      try {
        final decoded = json.decode(bodyText(response)) as Map<String, dynamic>;
        rejected = (decoded['rejected'] as List<dynamic>? ?? const [])
            .map((e) => SyncRejectedItem.fromJson(e as Map<String, dynamic>))
            .toList();
      } catch (_) {}
      throw SyncApiException(
        _l10n.syncErrorRejected(rejected.length),
        422,
        rejected,
        'validation_failed',
      );
    } else {
      final body = bodyText(response);
      throw SyncApiException(
        _extractError(body, _l10n.syncErrorSyncFailed),
        response.statusCode,
        const [],
        _extractErrorCode(body),
      );
    }
  }

  /// Azzera sul server il blob di posizionamento dell'account e restituisce la
  /// nuova versione. Gli altri dispositivi la applicheranno alla prossima sync.
  Future<int> resetOrdering({
    required String baseUrl,
    required String token,
  }) async {
    final clean = _cleanUrl(baseUrl);
    final uri = Uri.parse('$clean/api/v1/ordering/reset');

    final response = await _send(
      _request('POST', uri, headers: _headers(token: token)),
      timeout: _settingsTimeout,
    );

    if (response.statusCode == 200) {
      final decoded = json.decode(bodyText(response)) as Map<String, dynamic>;
      return (decoded['version'] as num?)?.toInt() ?? 0;
    }
    _apiError(response, _l10n.syncErrorOrderingReset);
  }

  /// POST con timeout «a progressi» (Y-05). Il corpo parte a blocchi e la
  /// risposta si legge a flusso; un watchdog scatta solo se NESSUN byte si muove
  /// per il tempo consentito dalla fase in corso (connessione, invio,
  /// attesa del server, ricezione) o se si supera il tetto assoluto.
  ///
  /// Allo scadere si lancia `TimeoutException` (come il vecchio `.timeout`, e
  /// quindi trattata come errore di rete transitorio dal chiamante) e, se la
  /// risposta era in ricezione, se ne annulla la lettura chiudendo la
  /// connessione. L'invio fermo non è annullabile con `http.Client`: come
  /// prima, resta in sospeso finché il sistema operativo non lo chiude.
  ///
  /// Il corpo della risposta non può superare [maxSyncResponseBytes]: il
  /// `Content-Length` dichiarato viene controllato subito e, se manca o
  /// mente, la lettura si ferma al primo byte oltre il tetto.
  Future<http.Response> _postWithProgressTimeout(
    Uri uri,
    Map<String, String> headers,
    Uint8List body,
  ) {
    final t = _timeouts;
    final failure = Completer<http.Response>();
    Timer? watchdog;
    StreamSubscription<List<int>>? subscription;
    var finished = false;

    void fail(Duration limit, String what) {
      if (finished) return;
      finished = true;
      watchdog?.cancel();
      final sub = subscription;
      if (sub != null) unawaited(sub.cancel());
      failure.completeError(
        TimeoutException('Sync senza progressi: $what', limit),
      );
    }

    void arm(Duration limit, String what) {
      if (finished) return;
      watchdog?.cancel();
      watchdog = Timer(limit, () => fail(limit, what));
    }

    final totalTimer = Timer(
      t.total,
      () => fail(t.total, 'tempo totale superato'),
    );
    final request =
        _ProgressRequest(
            'POST',
            uri,
            body,
            onChunk: () => arm(t.idle, 'invio fermo'),
            onUploaded: () => arm(t.serverWait, 'nessuna risposta dal server'),
          )
          ..headers.addAll(headers)
          // SEC-01: mai seguire redirect con note e Bearer a bordo.
          ..followRedirects = false
          ..maxRedirects = 0;
    arm(t.connect, 'connessione');

    final work = () async {
      final streamed = await _client.send(request);
      if (finished) {
        // Watchdog/scadenza già scattati mentre si attendevano gli header
        // (R-08): il chiamante ha già il TimeoutException e può ritentare;
        // questo corpo non deve essere accumulato da nessuno in background.
        unawaited(streamed.stream.listen(null).cancel());
        throw TimeoutException('Sync senza progressi: risposta tardiva');
      }
      if (isHttpRedirectStatus(streamed.statusCode)) {
        await streamed.stream.listen(null).cancel();
        throw SyncApiException(
          redirectRefusedMessage,
          streamed.statusCode,
          const [],
          'redirect_refused',
        );
      }
      arm(t.idle, 'risposta ferma');
      final declared = streamed.contentLength;
      if (declared != null && declared > maxSyncResponseBytes) {
        await streamed.stream.listen(null).cancel();
        throw SyncApiException(_l10n.syncErrorInvalidResponse, 502);
      }
      final received = Completer<Uint8List>();
      final builder = BytesBuilder(copy: false);
      var receivedBytes = 0;
      subscription = streamed.stream.listen(
        (chunk) {
          // Scadenza già scattata: fail() ha annullato la sottoscrizione,
          // ma un chunk già in coda non deve riprendere ad accumulare.
          if (finished) return;
          if (receivedBytes + chunk.length > maxSyncResponseBytes) {
            unawaited(subscription?.cancel());
            if (!received.isCompleted) {
              received.completeError(
                SyncApiException(_l10n.syncErrorInvalidResponse, 502),
              );
            }
            return;
          }
          receivedBytes += chunk.length;
          builder.add(chunk);
          arm(t.idle, 'risposta ferma');
        },
        onError: (Object error, StackTrace stack) {
          if (!received.isCompleted) received.completeError(error, stack);
        },
        onDone: () {
          if (!received.isCompleted) received.complete(builder.takeBytes());
        },
        cancelOnError: true,
      );
      final bytes = await received.future;
      return http.Response.bytes(
        bytes,
        streamed.statusCode,
        request: streamed.request,
        headers: streamed.headers,
        isRedirect: streamed.isRedirect,
        persistentConnection: streamed.persistentConnection,
        reasonPhrase: streamed.reasonPhrase,
      );
    }();

    return Future.any<http.Response>([work, failure.future]).whenComplete(() {
      finished = true;
      watchdog?.cancel();
      totalTimer.cancel();
    });
  }

  String _extractError(String body, String fallback) {
    // SEC-13: il testo del server finisce in UI: sanificato e troncato,
    // mai verbatim senza tetto. L'estrazione è tollerante al corpo
    // troncato al tetto degli errori (R-15).
    return extractServerError(body).message ?? fallback;
  }

  String? _extractErrorCode(String body) => extractServerError(body).code;

  Never _apiError(http.Response response, String fallback) {
    final body = bodyText(response);
    final message = _extractError(body, fallback);
    final code = _extractErrorCode(body);
    if (response.statusCode == 403 && code == 'account_blocked') {
      throw SyncApiException(
        _l10n.syncErrorAccountBlocked,
        403,
        const [],
        'account_blocked',
      );
    }
    throw SyncApiException(message, response.statusCode, const [], code);
  }
}
