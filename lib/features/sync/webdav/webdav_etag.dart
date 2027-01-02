/// Forma canonica unica degli ETag WebDAV e confronti sicuri.
///
/// Perché esiste: non tutti i server emettono la stessa forma per lo
/// stesso ETag. In particolare WsgiDAV (e lo stile Apache mod_dav)
/// restituisce l'header `ETag` virgolettato (`"abc"`, forma RFC 7232)
/// ma `DAV:getetag` nel PROPFIND senza virgolette (`abc`). Confrontare
/// le stringhe grezze fa fallire per sempre la verifica di
/// precondizione prima del MOVE atomico: primo sync ok, dal secondo
/// ogni scrittura con precondizione è un 412 retryable eterno.
///
/// Forma canonica (l'unica che il resto del codice deve vedere,
/// salvare in stato base/fingerprint e inviare in `If-Match`/
/// `If-None-Match`):
/// - forte: `"<opaco>"`
/// - debole: `W/"<opaco>"`
/// dove `<opaco>` è composto solo da caratteri `etagc` RFC 7232
/// (`%x21 / %x23-7E / obs-text`): niente spazi, niente virgolette,
/// niente controlli. È esattamente l'opaco che il server mette tra
/// virgolette nell'header, quindi la forma canonica è anche la forma
/// da inviare sul filo — ma solo se l'opaco è ASCII: un opaco
/// non-ASCII (obs-text/Unicode da getetag) resta canonico e
/// confrontabile per fingerprint, però [strongETagOrNull] lo
/// rifiuta, perché la codifica header di quei caratteri non è
/// certa (latin-1 vs UTF-8) e un `If-Match` alterato sul filo
/// darebbe 412/falso diverso a ogni giro.
///
/// Normalizzazione ([normalizeETag]), deliberatamente stretta:
/// - whitespace ASCII esterno (SP/HTAB, più CR/LF da XML
///   pretty-printed) rimosso; il whitespace Unicode (NBSP ecc.)
///   NON è rimosso: è contenuto opaco, quindi un ETag che lo
///   contiene resta distinto da quello senza;
/// - `"abc"` e `abc` (getetag senza virgolette) -> `"abc"`;
/// - `W/"abc"`, `W/abc` e `W/ "abc"` -> `W/"abc"`: un debole resta
///   debole, mai rafforzato. Anche il prefisso minuscolo `w/` è
///   trattato come debole: non è RFC, ma rafforzarlo sarebbe peggio
///   che perdere una precondizione su un opaco patologico che inizia
///   per `w/`;
/// - assente/vuoto/solo spazi -> null;
/// - oltre [kWebDavETagMaxLength] caratteri (grezzo o forma
///   canonica) o con caratteri di controllo interni -> null:
///   tetto di ingestione, mai troncamento (un ETag enorme o con
///   controlli è input ostile/corrotto, non un fingerprint da
///   persistere; null = assente, confronti conservativi).
///
/// Sicurezza — cosa NON viene normalizzato: un valore che non è né
/// forma virgolettata valida né opaco nudo valido (spazi interni,
/// virgolette interne o escape tipo `"a\"b"`, virgoletta non chiusa,
/// `W/` senza opaco) viene restituito grezzo (solo trim esterno).
/// Così due ETag diversi non collidono mai per normalizzazione
/// eccessiva, un malformato non collide con una forma canonica
/// (l'opaco canonico non contiene spazi né virgolette) e resta
/// confrontabile per fingerprint, ma [strongETagOrNull] lo rifiuta:
/// mai inviato in una precondizione. Le virgolette singole non sono
/// delimitatori: `'abc'` è un opaco nudo diverso da `abc`.
library;

/// Tetto di ingestione ETag: oltre, il valore diventa null ovunque
/// (entry PROPFIND, header, stato legacy da JSON), mai troncato.
const int kWebDavETagMaxLength = 512;

/// Vero se ogni carattere è `etagc` RFC 7232. L'opaco vuoto è valido
/// solo in forma virgolettata (`""`); nudo equivale ad assente.
bool _isOpaqueTag(String value) => value.codeUnits.every(
  (u) => u == 0x21 || (u >= 0x23 && u <= 0x7e) || u >= 0x80,
);

/// Come [_isOpaqueTag] ma solo ASCII stampabile: è l'unico opaco
/// che si può rimettere in un header `If-Match`/`If-None-Match`
/// senza dubbi di codifica.
bool _isAsciiOpaqueTag(String value) =>
    value.codeUnits.every((u) => u == 0x21 || (u >= 0x23 && u <= 0x7e));

/// Trim del solo whitespace ASCII (SP/HTAB/CR/LF). `String.trim`
/// rimuove anche il whitespace Unicode (NBSP ecc.), che qui è
/// contenuto opaco valido: rimuoverlo ai bordi farebbe collidere
/// ETag diversi (`<NBSP>abc` con `abc`).
String _trimAsciiWhitespace(String value, {bool trimRight = true}) {
  bool isWs(int u) => u == 0x20 || u == 0x09 || u == 0x0a || u == 0x0d;
  var start = 0;
  var end = value.length;
  while (start < end && isWs(value.codeUnitAt(start))) {
    start++;
  }
  if (trimRight) {
    while (end > start && isWs(value.codeUnitAt(end - 1))) {
      end--;
    }
  }
  return value.substring(start, end);
}

/// Normalizza [etag] nella forma canonica descritta sopra.
/// Null se assente/vuoto; grezzo (trim esterno) se malformato.
String? normalizeETag(String? etag) {
  if (etag == null) return null;
  final raw = _trimAsciiWhitespace(etag);
  if (raw.isEmpty) return null;
  // Tetto di ingestione: enorme o con controlli interni (il trim ha
  // già rimosso SP/HTAB/CR/LF ai bordi) = assente, mai troncato né
  // preservato grezzo da persistere/confrontare.
  if (raw.length > kWebDavETagMaxLength ||
      raw.codeUnits.any((u) => u < 0x20 || u == 0x7f)) {
    return null;
  }

  var weak = false;
  var value = raw;
  if (value.length >= 2 &&
      (value[0] == 'W' || value[0] == 'w') &&
      value[1] == '/') {
    weak = true;
    value = _trimAsciiWhitespace(value.substring(2), trimRight: false);
    if (value.isEmpty) return raw; // `W/` senza opaco: malformato.
  }

  final String opaque;
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    opaque = value.substring(1, value.length - 1);
    // Virgolette interne/spazi/escape: non è un entity-tag valido e
    // non va "riparato" (colliderebbe con opachi diversi).
    if (!_isOpaqueTag(opaque)) return raw;
  } else {
    // Opaco nudo (getetag WsgiDAV/mod_dav): valido solo se è tutto
    // etagc, quindi senza spazi né virgolette.
    if (!_isOpaqueTag(value)) return raw;
    opaque = value;
  }
  final canonical = weak ? 'W/"$opaque"' : '"$opaque"';
  // Anche la forma canonica resta entro tetto (opaco nudo da 511-512
  // caratteri: le virgolette lo porterebbero oltre).
  return canonical.length > kWebDavETagMaxLength ? null : canonical;
}

/// ETag forte utilizzabile in `If-Match`/`If-None-Match`: forma
/// canonica `"<opaco>"` entro 256 caratteri sul filo, con opaco
/// solo ASCII (un opaco Unicode/obs-text resta confrontabile per
/// fingerprint ma non va in un header: codifica incerta). Debole
/// (anche nudo `W/abc`), assente o malformato = null = nessuna
/// precondizione inviata (design §10). Un opaco nudo valido viene
/// virgolettato: è la forma che il server stesso usa nell'header
/// `ETag`.
String? strongETagOrNull(String? etag) {
  final canonical = normalizeETag(etag);
  if (canonical == null ||
      // Una singola virgoletta grezza (`"`) inizia e finisce con
      // `"` senza essere una coppia: senza questa guardia la
      // substring sotto è (1, 0) e lancia RangeError.
      canonical.length < 2 ||
      canonical.length > 256 ||
      canonical.startsWith('W/') ||
      !canonical.startsWith('"') ||
      !canonical.endsWith('"')) {
    return null;
  }
  // La forma canonica valida ha già opaco etagc; questo controllo
  // scarta i malformati preservati grezzi tipo `"con spazio"` e
  // gli opachi non-ASCII.
  final inner = canonical.substring(1, canonical.length - 1);
  return _isAsciiOpaqueTag(inner) ? canonical : null;
}

/// Uguaglianza ETag sulla forma canonica: `"abc"` == `abc`,
/// `W/"abc"` != `"abc"`, assente == vuoto. I malformati si
/// confrontano grezzi (trim esterno), senza collisioni indotte.
bool sameETag(String? a, String? b) => normalizeETag(a) == normalizeETag(b);
