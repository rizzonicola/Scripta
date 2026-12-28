import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Guardie di trasporto condivise da sync e blob (SEC-01/SEC-02).
///
/// PERCHÉ esiste: le convenience API di `package:http` (`get`/`post`/...)
/// seguono i redirect con le regole di `dart:io` (sottodominio e downgrade
/// same-host portano `Authorization` fuori dall'origine configurata) e
/// accumulano l'intero corpo in RAM senza tetto; inoltre un `.timeout()`
/// su quelle API abbandona il future ma NON ferma l'accumulo. Qui ogni
/// richiesta parte con `followRedirects = false`, i 3xx sono un errore
/// esplicito, il corpo si legge a stream con un tetto di byte e la
/// scadenza annulla davvero la sottoscrizione.

/// Tetto per i corpi "piccoli" attesi: auth, impostazioni, config blob,
/// sessioni di upload. Le risposte legittime sono JSON di pochi KiB.
const int kHttpSmallBodyMaxBytes = 256 * 1024;

/// Tetto per i corpi d'errore: oltre, il corpo viene troncato (lo status
/// resta quello del server) invece di accumulare pagine arbitrarie.
const int kHttpErrorBodyMaxBytes = 64 * 1024;

/// Il server ha risposto con un redirect: mai seguito. Seguirlo potrebbe
/// portare credenziali e contenuti verso un'altra origine o in chiaro,
/// aggirando la validazione dell'URL configurato.
class HttpRedirectException implements Exception {
  const HttpRedirectException(this.statusCode, this.location);

  final int statusCode;

  /// Valore grezzo dell'header `Location`, solo per diagnostica: non va
  /// mostrato all'utente né usato per una seconda richiesta.
  final String? location;

  @override
  String toString() => 'HttpRedirectException: HTTP $statusCode';
}

/// Il corpo della risposta ha superato il tetto consentito e la lettura è
/// stata interrotta.
class HttpBodyTooLargeException implements Exception {
  const HttpBodyTooLargeException(this.statusCode, this.limitBytes);

  final int statusCode;
  final int limitBytes;

  @override
  String toString() =>
      'HttpBodyTooLargeException: HTTP $statusCode oltre $limitBytes byte';
}

/// Solo i 3xx che sono davvero redirect da non seguire (R-14): 300/304/
/// 305/306 non spostano la richiesta altrove (304 = "non modificato") e
/// vanno trattati come risposte/errore generico dal chiamante, non come
/// un redirect rifiutato. 305 (Use Proxy) è deprecato e nessun client
/// moderno lo onora; se arriva, finisce nel ramo d'errore generico.
bool isHttpRedirectStatus(int statusCode) =>
    statusCode == 301 ||
    statusCode == 302 ||
    statusCode == 303 ||
    statusCode == 307 ||
    statusCode == 308;

/// Invia [request] senza seguire redirect e legge il corpo a stream.
///
/// - 3xx: annulla il corpo e lancia [HttpRedirectException]; nessuna
///   seconda richiesta parte, quindi nessun header viene reinoltrato.
/// - Corpo oltre [maxBodyBytes] (status < 400): annulla e lancia
///   [HttpBodyTooLargeException]. Per gli status d'errore il corpo viene
///   invece troncato a [errorMaxBodyBytes], così status e codice d'errore
///   restano leggibili senza accumulare oltre il tetto.
/// - [discardBody]: il corpo non serve (health, logout): viene annullato
///   subito, senza accumulare nulla.
/// - [timeout] copre invio + lettura: allo scadere la sottoscrizione al
///   corpo viene annullata (l'accumulo si ferma davvero) e viene lanciato
///   [TimeoutException]. Se la scadenza scatta prima che gli header
///   arrivino, il corpo viene annullato appena arriva.
Future<http.Response> guardedSend(
  http.Client client,
  http.BaseRequest request, {
  required Duration timeout,
  int maxBodyBytes = kHttpSmallBodyMaxBytes,
  int errorMaxBodyBytes = kHttpErrorBodyMaxBytes,
  bool discardBody = false,
}) {
  request.followRedirects = false;
  request.maxRedirects = 0;

  final completer = Completer<http.Response>();
  StreamSubscription<List<int>>? subscription;
  var settled = false;

  void settleError(Object error, StackTrace stack) {
    if (settled) return;
    settled = true;
    final sub = subscription;
    subscription = null;
    if (sub != null) unawaited(sub.cancel());
    completer.completeError(error, stack);
  }

  final timer = Timer(
    timeout,
    () => settleError(
      TimeoutException('Richiesta senza risposta entro $timeout', timeout),
      StackTrace.current,
    ),
  );

  () async {
    final http.StreamedResponse streamed;
    try {
      streamed = await client.send(request);
    } catch (e, st) {
      timer.cancel();
      settleError(e, st);
      return;
    }
    if (settled) {
      // Scadenza già scattata mentre si attendevano gli header: il corpo
      // non deve essere accumulato da nessuno.
      unawaited(streamed.stream.listen(null).cancel());
      return;
    }
    final status = streamed.statusCode;
    if (isHttpRedirectStatus(status)) {
      timer.cancel();
      unawaited(streamed.stream.listen(null).cancel());
      settleError(
        HttpRedirectException(status, streamed.headers['location']),
        StackTrace.current,
      );
      return;
    }
    if (discardBody) {
      timer.cancel();
      unawaited(streamed.stream.listen(null).cancel());
      settled = true;
      completer.complete(
        http.Response.bytes(
          const <int>[],
          status,
          request: streamed.request,
          headers: streamed.headers,
          isRedirect: streamed.isRedirect,
          persistentConnection: streamed.persistentConnection,
          reasonPhrase: streamed.reasonPhrase,
        ),
      );
      return;
    }

    final isError = status >= 400;
    final limit = isError ? errorMaxBodyBytes : maxBodyBytes;
    final declared = streamed.contentLength;
    if (!isError && declared != null && declared > limit) {
      timer.cancel();
      unawaited(streamed.stream.listen(null).cancel());
      settleError(HttpBodyTooLargeException(status, limit), StackTrace.current);
      return;
    }

    final builder = BytesBuilder(copy: false);
    var received = 0;
    subscription = streamed.stream.listen(
      (chunk) {
        if (settled) return;
        if (received + chunk.length > limit) {
          if (isError) {
            // Tronca: conserva solo i byte fino al tetto e chiudi. Status
            // e inizio del JSON d'errore restano utilizzabili.
            final keep = limit - received;
            if (keep > 0) {
              builder.add(
                Uint8List.sublistView(
                  chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
                  0,
                  keep,
                ),
              );
            }
            timer.cancel();
            settled = true;
            final sub = subscription;
            subscription = null;
            if (sub != null) unawaited(sub.cancel());
            completer.complete(
              http.Response.bytes(
                builder.takeBytes(),
                status,
                request: streamed.request,
                headers: streamed.headers,
                isRedirect: streamed.isRedirect,
                persistentConnection: streamed.persistentConnection,
                reasonPhrase: streamed.reasonPhrase,
              ),
            );
          } else {
            timer.cancel();
            settleError(
              HttpBodyTooLargeException(status, limit),
              StackTrace.current,
            );
          }
          return;
        }
        received += chunk.length;
        builder.add(chunk);
      },
      onError: (Object e, StackTrace st) {
        timer.cancel();
        settleError(e, st);
      },
      onDone: () {
        timer.cancel();
        if (settled) return;
        settled = true;
        subscription = null;
        completer.complete(
          http.Response.bytes(
            builder.takeBytes(),
            status,
            request: streamed.request,
            headers: streamed.headers,
            isRedirect: streamed.isRedirect,
            persistentConnection: streamed.persistentConnection,
            reasonPhrase: streamed.reasonPhrase,
          ),
        );
      },
      cancelOnError: true,
    );
  }();

  return completer.future;
}

/// Avvolge lo stream di un download con tetto assoluto di byte, timeout di
/// inattività e scadenza totale (SEC-08): un server che gocciola byte
/// indefinitamente o consegna più del consentito viene interrotto, con
/// annullamento della sottoscrizione a monte.
///
/// La backpressure è propagata (R-04): se il consumatore mette in pausa
/// (es. mentre scrive su disco), anche la sorgente viene messa in pausa,
/// così i chunk non si accumulano senza limite nel buffer del controller.
/// Durante la pausa il timer di inattività è sospeso — misura il silenzio
/// della rete, non la lentezza del consumatore — mentre la scadenza
/// totale continua a correre.
///
/// Oltre [maxBytes] l'errore è [HttpBodyTooLargeException]; inattività e
/// scadenza totale producono [TimeoutException], come il precedente
/// `stream.timeout(...)`.
Stream<List<int>> guardedByteStream(
  Stream<List<int>> source, {
  required int maxBytes,
  required Duration idleTimeout,
  required Duration totalTimeout,
  int statusCode = 200,
}) {
  late StreamController<List<int>> controller;
  StreamSubscription<List<int>>? subscription;
  Timer? idleTimer;
  Timer? totalTimer;
  var received = 0;
  var done = false;
  var listened = false;

  void stop() {
    idleTimer?.cancel();
    totalTimer?.cancel();
    final sub = subscription;
    subscription = null;
    if (sub != null) unawaited(sub.cancel());
  }

  void fail(Object error, StackTrace stack) {
    if (done) return;
    done = true;
    stop();
    controller.addError(error, stack);
    unawaited(controller.close());
  }

  void armIdle() {
    idleTimer?.cancel();
    idleTimer = Timer(
      idleTimeout,
      () => fail(
        TimeoutException('Download fermo da $idleTimeout', idleTimeout),
        StackTrace.current,
      ),
    );
  }

  controller = StreamController<List<int>>(
    onListen: () {
      listened = true;
      if (done) return; // scadenza già scattata: errore già in coda
      armIdle();
      subscription = source.listen(
        (chunk) {
          if (done) return;
          received += chunk.length;
          if (received > maxBytes) {
            fail(
              HttpBodyTooLargeException(statusCode, maxBytes),
              StackTrace.current,
            );
            return;
          }
          armIdle();
          controller.add(chunk);
        },
        onError: fail,
        onDone: () {
          if (done) return;
          done = true;
          stop();
          unawaited(controller.close());
        },
        cancelOnError: true,
      );
    },
    onPause: () {
      // Backpressure reale (R-04): senza questo, la pausa del consumatore
      // si fermava al controller e la rete riempiva la RAM fino al tetto.
      idleTimer?.cancel();
      subscription?.pause();
    },
    onResume: () {
      if (done) return;
      armIdle();
      subscription?.resume();
    },
    onCancel: () async {
      done = true;
      stop();
    },
  );
  // La scadenza totale parte dalla creazione (cioè dalla risposta del
  // server), non dal primo ascolto: rimandare la lettura non la estende.
  totalTimer = Timer(totalTimeout, () {
    if (!listened && !done) {
      // Nessuno ha mai ascoltato: la sorgente non è sottoscritta e la
      // connessione resterebbe appesa. La si annulla subito; l'errore
      // resta in coda per un eventuale ascolto tardivo.
      unawaited(source.listen(null).cancel());
    }
    fail(
      TimeoutException(
        'Download oltre la scadenza totale di $totalTimeout',
        totalTimeout,
      ),
      StackTrace.current,
    );
  });
  return controller.stream;
}

/// Messaggio d'errore del server reso sicuro da mostrare (SEC-13): solo
/// stringhe, senza caratteri di controllo o bidi, spazi compattati e
/// lunghezza limitata. Restituisce null se non c'è nulla di utilizzabile,
/// così il chiamante usa il proprio messaggio localizzato.
String? sanitizeServerMessage(Object? raw, {int maxLength = 300}) {
  if (raw is! String) return null;
  final cleaned = StringBuffer();
  for (final rune in raw.runes) {
    final isControl =
        rune < 0x20 ||
        rune == 0x7f ||
        (rune >= 0x202a && rune <= 0x202e) || // bidi embedding/override
        (rune >= 0x2066 && rune <= 0x2069) || // bidi isolates
        rune == 0xfeff;
    cleaned.writeCharCode(isControl ? 0x20 : rune);
  }
  final compact = cleaned.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  if (compact.isEmpty) return null;
  if (compact.length <= maxLength) return compact;
  // Taglio per rune: un substring a metà coppia surrogata lascerebbe un
  // surrogato solitario da mostrare in UI (R-19).
  return '${String.fromCharCodes(compact.runes.take(maxLength))}…';
}

/// Codice d'errore stabile del server, solo se ha la forma attesa
/// (`account_blocked`, `rate_limited`, ...). Altrimenti null (SEC-13).
String? sanitizeServerCode(Object? raw) {
  if (raw is! String) return null;
  return RegExp(r'^[a-z0-9][a-z0-9_.-]{0,63}$').hasMatch(raw) ? raw : null;
}

/// Estrae messaggio e codice da un corpo d'errore JSON, anche troncato al
/// tetto di [kHttpErrorBodyMaxBytes] (R-15): se il troncamento cade a metà
/// JSON, `jsonDecode` fallirebbe e codice/messaggio andrebbero persi,
/// quindi si ripiega su una ricerca tollerante nel prefisso ricevuto.
/// Entrambi i valori passano comunque dalla sanificazione SEC-13.
({String? message, String? code}) extractServerError(String body) {
  try {
    final decoded = jsonDecode(body);
    if (decoded is Map<String, dynamic>) {
      return (
        message: sanitizeServerMessage(decoded['error']),
        code: sanitizeServerCode(decoded['code']),
      );
    }
  } catch (_) {
    // Corpo troncato o non JSON: si prova il prefisso qui sotto.
  }
  // La ricerca tollerante guarda solo il prefisso: oltre il tetto dei
  // corpi d'errore non c'è nulla che valga la scansione.
  final prefix = body.length > kHttpErrorBodyMaxBytes
      ? body.substring(0, kHttpErrorBodyMaxBytes)
      : body;
  final codeMatch = RegExp(
    r'"code"\s*:\s*"([a-z0-9][a-z0-9_.-]{0,63})"',
  ).firstMatch(prefix);
  String? message;
  final errorMatch = RegExp(
    r'"error"\s*:\s*"((?:[^"\\]|\\.)*)',
  ).firstMatch(prefix);
  if (errorMatch != null) {
    final captured = errorMatch.group(1)!;
    Object? unescaped;
    try {
      unescaped = jsonDecode('"$captured"');
    } catch (_) {
      unescaped = captured; // stringa troncata: resta il testo grezzo
    }
    message = sanitizeServerMessage(unescaped);
  }
  return (message: message, code: sanitizeServerCode(codeMatch?.group(1)));
}
