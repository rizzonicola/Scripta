// Link interni `#ancora` nella vista di lettura (issue #10).
//
// Dart puro, senza dipendenze da Flutter, così da poter essere testato in
// isolamento (vedi `test/markdown_anchor_test.dart`). Le funzioni sono
// O(n) sul testo dei titoli e vengono chiamate al cambio di contenuto
// (costruzione dell'indice) o al tocco su un link, mai in `build`.

/// Caratteri rimossi dallo slug: tutto ciò che non è lettera, segno
/// combinante, numero, punteggiatura connettore (include `_`), trattino o
/// spazio. È la stessa regola di GitHub (html-pipeline/github-slugger):
/// accenti e altre lettere Unicode restano, la punteggiatura sparisce.
final RegExp _slugRemoved = RegExp(
  r'[^\p{L}\p{M}\p{N}\p{Pc} -]',
  unicode: true,
);

/// Slug in stile GitHub per un titolo Markdown già reso in testo semplice.
///
/// Minuscolo, punteggiatura rimossa, ogni spazio diventa un trattino
/// (spazi multipli → trattini multipli, come GitHub). Gli spazi ai bordi
/// vengono tagliati prima: il testo di un titolo non li conserva. Un titolo
/// di sola punteggiatura (es. `!!!`) produce uno slug vuoto, che non è
/// un'ancora raggiungibile (vedi [markdownHeadingAnchors]).
String markdownHeadingSlug(String title) {
  return title
      .trim()
      .toLowerCase()
      .replaceAll(_slugRemoved, '')
      .replaceAll(' ', '-');
}

/// Ancora di ogni titolo, in ordine di apparizione e parallela a [titles].
///
/// I duplicati ricevono il suffisso `-1`, `-2`, ... come GitHub, e la
/// collisione con un titolo che già finisce in `-1` viene risolta saltando
/// al primo suffisso libero (es. `Sezione 1`, `Sezione`, `Sezione` →
/// `sezione-1`, `sezione`, `sezione-2`). Uno slug vuoto resta vuoto e non
/// reclama nessuna ancora: a differenza di github-slugger, il secondo
/// titolo di sola punteggiatura non diventa `-1`, così `#` nudo e le
/// ancore vuote non portano da nessuna parte.
List<String> markdownHeadingAnchors(List<String> titles) {
  // Ancora già assegnata → ultimo suffisso usato per quel titolo base.
  final occurrences = <String, int>{};
  final anchors = List<String>.filled(titles.length, '');
  for (var i = 0; i < titles.length; i++) {
    final base = markdownHeadingSlug(titles[i]);
    if (base.isEmpty) continue;
    var anchor = base;
    while (occurrences.containsKey(anchor)) {
      final next = (occurrences[base] ?? 0) + 1;
      occurrences[base] = next;
      anchor = '$base-$next';
    }
    occurrences[anchor] = 0;
    anchors[i] = anchor;
  }
  return anchors;
}

/// Indice ancora → posizione del titolo in [titles], per la risoluzione in
/// O(1) al tocco. Le ancore vuote sono escluse.
Map<String, int> markdownAnchorIndex(List<String> titles) {
  final anchors = markdownHeadingAnchors(titles);
  return <String, int>{
    for (var i = 0; i < anchors.length; i++)
      if (anchors[i].isNotEmpty) anchors[i]: i,
  };
}

/// Se [url] è un link interno (`#...`), restituisce lo slug del frammento
/// da cercare nell'indice delle ancore; altrimenti `null` (link esterno o
/// non interno, da trattare con `safeExternalUri`).
///
/// Il frammento viene percent-decodificato (`#titolo%20con%20spazi`,
/// `#citt%C3%A0`) con ripiego sul testo grezzo se la decodifica fallisce
/// (sequenze `%` invalide o UTF-8 malformato: mai un errore al tocco), poi
/// normalizzato con la stessa regola dei titoli: così anche
/// `#Titolo%20Con%20Spazi` trova il titolo «Titolo con spazi», dove GitHub
/// richiederebbe l'id esatto in minuscolo. `#` nudo o un frammento che si
/// riduce a slug vuoto restituiscono la stringa vuota: link interno senza
/// destinazione, nessuna azione.
String? markdownInternalAnchorSlug(String url) {
  final trimmed = url.trim();
  if (!trimmed.startsWith('#')) return null;
  var fragment = trimmed.substring(1);
  try {
    fragment = Uri.decodeComponent(fragment);
  } on ArgumentError {
    // Percent-encoding invalido: si prosegue col frammento grezzo.
  } on FormatException {
    // UTF-8 percent-codificato malformato: idem.
  }
  return markdownHeadingSlug(fragment);
}
