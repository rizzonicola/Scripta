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
/// da inviare sul filo.
///
/// Normalizzazione ([normalizeETag]), deliberatamente stretta:
/// - spazi esterni (OWS) rimossi;
/// - `"abc"` e `abc` (getetag senza virgolette) -> `"abc"`;
/// - `W/"abc"`, `W/abc` e `W/ "abc"` -> `W/"abc"`: un debole resta
///   debole, mai rafforzato. Anche il prefisso minuscolo `w/` è
///   trattato come debole: non è RFC, ma rafforzarlo sarebbe peggio
///   che perdere una precondizione su un opaco patologico che inizia
///   per `w/`;
/// - assente/vuoto/solo spazi -> null.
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

/// Vero se ogni carattere è `etagc` RFC 7232. L'opaco vuoto è valido
/// solo in forma virgolettata (`""`); nudo equivale ad assente.
bool _isOpaqueTag(String value) => value.codeUnits.every(
  (u) => u == 0x21 || (u >= 0x23 && u <= 0x7e) || u >= 0x80,
);

/// Normalizza [etag] nella forma canonica descritta sopra.
/// Null se assente/vuoto; grezzo (trim esterno) se malformato.
String? normalizeETag(String? etag) {
  if (etag == null) return null;
  final raw = etag.trim();
  if (raw.isEmpty) return null;

  var weak = false;
  var value = raw;
  if (value.length >= 2 &&
      (value[0] == 'W' || value[0] == 'w') &&
      value[1] == '/') {
    weak = true;
    value = value.substring(2).trimLeft();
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
  return weak ? 'W/"$opaque"' : '"$opaque"';
}

/// ETag forte utilizzabile in `If-Match`/`If-None-Match`: forma
/// canonica `"<opaco>"` entro 256 caratteri sul filo. Debole (anche
/// nudo `W/abc`), assente o malformato = null = nessuna precondizione
/// inviata (design §10). Un opaco nudo valido viene virgolettato:
/// è la forma che il server stesso usa nell'header `ETag`.
String? strongETagOrNull(String? etag) {
  final canonical = normalizeETag(etag);
  if (canonical == null ||
      canonical.length > 256 ||
      canonical.startsWith('W/') ||
      !canonical.startsWith('"') ||
      !canonical.endsWith('"')) {
    return null;
  }
  // La forma canonica valida ha già opaco etagc; questo controllo
  // scarta i malformati preservati grezzi tipo `"con spazio"`.
  final inner = canonical.substring(1, canonical.length - 1);
  return _isOpaqueTag(inner) ? canonical : null;
}

/// Uguaglianza ETag sulla forma canonica: `"abc"` == `abc`,
/// `W/"abc"` != `"abc"`, assente == vuoto. I malformati si
/// confrontano grezzi (trim esterno), senza collisioni indotte.
bool sameETag(String? a, String? b) => normalizeETag(a) == normalizeETag(b);
