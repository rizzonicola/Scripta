/// Errori tipizzati del trasporto WebDAV (design §10).
///
/// Regola di sicurezza: nessun errore contiene mai credenziali, header
/// `Authorization`, URL completi (il path Nextcloud contiene lo username)
/// o corpi di risposta del server. Solo tipo, status HTTP e informazioni
/// di retry: la UI mappa [WebDavErrorKind] su messaggi localizzati.
enum WebDavErrorKind {
  /// URL/credenziali/segmenti non validi, rilevati prima della rete.
  invalidConfig,

  /// 401: credenziali rifiutate. Stop, nessun retry automatico.
  authentication,

  /// 403: permessi insufficienti o sola lettura. Stop.
  forbidden,

  /// 404: risorsa assente.
  notFound,

  /// 405/501, oppure 200 con corpo non-207 a un PROPFIND: non è WebDAV.
  notWebDav,

  /// 409: genitore mancante (creare la collection e riprovare).
  parentMissing,

  /// 412: precondizione fallita (concorrenza). Retryable con backoff.
  preconditionFailed,

  /// 423: risorsa bloccata dal server. Retryable con backoff.
  locked,

  /// 413: file troppo grande per il server. Permanente, per-file.
  tooLarge,

  /// 429: rate limit. Retryable, rispetta `Retry-After`.
  rateLimited,

  /// 507: quota esaurita.
  quotaExceeded,

  /// 3xx: redirect mai seguito (design §8). URL da riconfigurare.
  redirect,

  /// 5xx generico / 503 manutenzione. Retryable.
  serverError,

  /// Altri status HTTP inattesi.
  httpError,

  /// Errore di rete (DNS, connessione): distinto da [timeout] e [tls].
  network,

  /// TLS/handshake/certificato: non retryable, va risolto dall'utente
  /// (mai eccezioni per-host o certificati self-signed, §8).
  tls,

  /// Il server offre solo Digest (Apache mod_dav tipico): nessun
  /// downgrade silenzioso, errore chiaro (§8).
  digestOnly,

  /// Errore locale (stream sorgente upload rotto, byte != dichiarati):
  /// non è colpa del server, non retryable in automatico.
  localError,

  /// Scadenza superata.
  timeout,

  /// Risposta malformata o oltre i tetti (XML, manifest, dimensioni).
  invalidResponse,

  /// Manifest con `format` superiore al supportato: sola lettura.
  unsupportedFormat,

  /// Checksum del manifest non corrispondente (troncamento/corruzione).
  checksumMismatch,

  /// Contenuto remoto che non supera la validazione (input non fidato).
  validation,
}

class WebDavException implements Exception {
  const WebDavException(
    this.kind, {
    this.statusCode,
    this.retryable = false,
    this.retryAfter,
  });

  final WebDavErrorKind kind;
  final int? statusCode;

  /// True solo per errori transitori (412/423/429/503/5xx/rete/timeout):
  /// 401/403/413/507 non sono mai retryable in automatico.
  final bool retryable;

  /// `Retry-After` del server, se presente e plausibile.
  final Duration? retryAfter;

  /// Mappa uno status HTTP d'errore sulla tassonomia. [retryAfterHeader]
  /// è il valore grezzo dell'header, parsato e limitato qui.
  factory WebDavException.fromStatus(int status, {String? retryAfterHeader}) {
    final retryAfter = parseRetryAfter(retryAfterHeader);
    return switch (status) {
      401 => WebDavException(
        WebDavErrorKind.authentication,
        statusCode: status,
      ),
      403 => WebDavException(WebDavErrorKind.forbidden, statusCode: status),
      404 => WebDavException(WebDavErrorKind.notFound, statusCode: status),
      405 ||
      501 => WebDavException(WebDavErrorKind.notWebDav, statusCode: status),
      409 => WebDavException(WebDavErrorKind.parentMissing, statusCode: status),
      412 => WebDavException(
        WebDavErrorKind.preconditionFailed,
        statusCode: status,
        retryable: true,
        retryAfter: retryAfter,
      ),
      413 => WebDavException(WebDavErrorKind.tooLarge, statusCode: status),
      423 => WebDavException(
        WebDavErrorKind.locked,
        statusCode: status,
        retryable: true,
        retryAfter: retryAfter,
      ),
      408 || 425 => WebDavException(
        WebDavErrorKind.serverError,
        statusCode: status,
        retryable: true,
        retryAfter: retryAfter,
      ),
      429 => WebDavException(
        WebDavErrorKind.rateLimited,
        statusCode: status,
        retryable: true,
        retryAfter: retryAfter,
      ),
      507 => WebDavException(WebDavErrorKind.quotaExceeded, statusCode: status),
      >= 500 && < 600 => WebDavException(
        WebDavErrorKind.serverError,
        statusCode: status,
        retryable: true,
        retryAfter: retryAfter,
      ),
      _ => WebDavException(WebDavErrorKind.httpError, statusCode: status),
    };
  }

  bool get isNotFound => kind == WebDavErrorKind.notFound;

  @override
  String toString() =>
      'WebDavException(${kind.name}'
      '${statusCode == null ? '' : ', HTTP $statusCode'}'
      '${retryable ? ', retryable' : ''})';
}

/// `format` del manifest superiore al supportato: errore dedicato così
/// l'integratore può fermarsi in sola lettura senza riscrivere nulla.
/// [format] è saturato a int64 massimo se il valore dichiarato lo supera.
class WebDavUnsupportedFormatException extends WebDavException {
  const WebDavUnsupportedFormatException(this.format)
    : super(WebDavErrorKind.unsupportedFormat);

  final int format;

  @override
  String toString() => 'WebDavUnsupportedFormatException(format $format)';
}

/// Parsa `Retry-After` (secondi o data HTTP), limitato a [0, 1 ora]:
/// un server ostile non deve poter parcheggiare la sync per giorni.
Duration? parseRetryAfter(String? header, {DateTime? now}) {
  if (header == null) return null;
  final value = header.trim();
  if (value.isEmpty) return null;
  const maxSeconds = 3600;
  // Overflow: una sequenza di sole cifre oltre int64 è comunque "molto
  // più del tetto", non un valore da ignorare.
  if (RegExp(r'^\d+$').hasMatch(value) && value.length > 9) {
    return const Duration(seconds: maxSeconds);
  }
  final seconds = int.tryParse(value);
  if (seconds != null) {
    if (seconds < 0) return null;
    return Duration(seconds: seconds > maxSeconds ? maxSeconds : seconds);
  }
  final date = _tryParseHttpDate(value);
  if (date == null) return null;
  final diff = date.difference((now ?? DateTime.now()).toUtc());
  if (diff.isNegative) return Duration.zero;
  return diff > const Duration(seconds: maxSeconds)
      ? const Duration(seconds: maxSeconds)
      : diff;
}

DateTime? _tryParseHttpDate(String value) {
  // Formati RFC 9110: IMF-fixdate, RFC 850, asctime. DateTime.parse non
  // li accetta; si normalizza IMF-fixdate ("Sun, 06 Nov 1994 08:49:37 GMT")
  // che è l'unico che i server devono generare.
  final match = RegExp(
    r'^[A-Z][a-z]{2}, (\d{2}) ([A-Z][a-z]{2}) (\d{4}) '
    r'(\d{2}):(\d{2}):(\d{2}) GMT$',
  ).firstMatch(value);
  if (match == null) return null;
  const months = {
    'Jan': 1,
    'Feb': 2,
    'Mar': 3,
    'Apr': 4,
    'May': 5,
    'Jun': 6,
    'Jul': 7,
    'Aug': 8,
    'Sep': 9,
    'Oct': 10,
    'Nov': 11,
    'Dec': 12,
  };
  final month = months[match.group(2)];
  if (month == null) return null;
  try {
    return DateTime.utc(
      int.parse(match.group(3)!),
      month,
      int.parse(match.group(1)!),
      int.parse(match.group(4)!),
      int.parse(match.group(5)!),
      int.parse(match.group(6)!),
    );
  } on FormatException {
    return null;
  }
}

/// Errori di collegamento/recupero non coperti dalla tassonomia HTTP:
/// tipizzati come [WebDavErrorKind] così la UI li localizza senza
/// interpretare testi. Vive qui (non in webdav_connect) perché
/// SyncConfig lo espone senza importare client/discovery.
enum WebDavConnectError {
  manifestMissingWithFiles,
  manifestUnreadable,
  vaultMismatch,
  confirmationRequired,
  accountSwitchConfirmationRequired,

  /// Permesso Android di rete locale negato: senza, il sistema lascia
  /// in timeout ogni connessione verso un server WebDAV in LAN.
  localNetworkPermissionDenied,

  /// Http verso un nome di server con il blocco attivo: collegamento
  /// rifiutato prima di qualsiasi richiesta; la UI nomina lo switch.
  httpNameBlockedBySetting,

  /// Http verso un nome che non risolve solo a indirizzi
  /// privati/locali: rifiutato sempre, anche col blocco spento.
  httpNameNotPrivate,

  /// Stato base locale illeggibile o scritto da una versione futura
  /// (`v` superiore): sync bloccata, nessuna adozione/cancellazione
  /// automatica. Via d'uscita solo esplicita: reset del solo stato
  /// base/identità sync locale, con conferma.
  localStateUnreadable,

  /// Stato base locale incoerente: storia di sync presente ma identità
  /// della libreria (`vault_id`) assente. Senza identità non si può
  /// distinguere la libreria giusta da una estranea: blocco con la
  /// stessa via di recupero esplicita di [localStateUnreadable].
  localStateInconsistent,

  /// Libreria remota regredita o divergente rispetto a quella vista
  /// all'ultimo sync (generation indietro, fork a pari generation,
  /// manifest sparito dopo un sync riuscito: tipico ripristino del
  /// server da backup). Mai rollback silenzioso dello stato base:
  /// blocco con recupero esplicito come sopra.
  remoteStateRegressed,
}

extension WebDavConnectErrorRecovery on WebDavConnectError {
  /// Vero per i blocchi di integrità dello stato che l'utente può
  /// risolvere solo con il reset esplicito dello stato base locale
  /// (dialog di conferma): la UI mostra l'azione di recupero solo
  /// per questi, mai per gli altri errori di collegamento.
  bool get requiresStateRecovery => switch (this) {
    WebDavConnectError.localStateUnreadable ||
    WebDavConnectError.localStateInconsistent ||
    WebDavConnectError.remoteStateRegressed => true,
    _ => false,
  };
}

class WebDavConnectException implements Exception {
  const WebDavConnectException(this.error);
  final WebDavConnectError error;

  @override
  String toString() => 'WebDavConnectException(${error.name})';
}
