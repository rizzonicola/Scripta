/// Validazione condivisa dell'URL di un server (sync e trasferimento blob).
///
/// PERCHÉ esiste: la regola è di sicurezza — il token viaggia in un header
/// `Authorization`, quindi http in chiaro è ammesso solo verso il loopback.
/// Una sola implementazione evita che sync e blob divergano.
enum ServerUrlProblem { scheme, components, insecure }

class ServerUrlException implements Exception {
  const ServerUrlException(this.problem);
  final ServerUrlProblem problem;
}

/// Valida schema, host e componenti e restituisce la forma NORMALIZZATA
/// dell'URL (SEC-14), così URL validato, URL usato nelle richieste e
/// URL-chiave coincidono: schema e host minuscoli, porta di default
/// rimossa, punto finale dell'host rimosso, segmenti `.`/`..` risolti,
/// slash duplicate e finali eliminate, percent-encoding canonico.
/// Lancia [ServerUrlException] con il motivo specifico, così ogni
/// chiamante mantiene le proprie eccezioni e i propri messaggi.
String cleanServerUrl(String baseUrl) {
  final url = baseUrl.trim();
  // Spazi interni, controlli e backslash non hanno un significato
  // univoco tra parser e proxy: rifiutati invece di "interpretati".
  for (final rune in url.runes) {
    if (rune <= 0x20 || rune == 0x7f || rune == 0x5c) {
      throw const ServerUrlException(ServerUrlProblem.components);
    }
  }
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !(uri.scheme == 'http' || uri.scheme == 'https') ||
      uri.host.isEmpty) {
    throw const ServerUrlException(ServerUrlProblem.scheme);
  }
  if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
    throw const ServerUrlException(ServerUrlProblem.components);
  }
  if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) {
    throw const ServerUrlException(ServerUrlProblem.components);
  }
  var host = uri.host.toLowerCase();
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  if (host.isEmpty) {
    throw const ServerUrlException(ServerUrlProblem.scheme);
  }
  if (uri.scheme == 'http' && !_isLoopbackHost(host)) {
    throw const ServerUrlException(ServerUrlProblem.insecure);
  }
  // Uri.parse ha già risolto i segmenti dot e canonizzato il
  // percent-encoding; restano da eliminare i segmenti vuoti (slash
  // duplicate/finali). Ricostruire dai segmenti decodificati li
  // ricodifica in forma canonica (es. %2F resta %2F, non diventa /).
  final segments = [
    for (final segment in uri.pathSegments)
      if (segment.isNotEmpty) segment,
  ];
  return Uri(
    scheme: uri.scheme,
    host: host,
    // hasPort è falso anche con la porta di default esplicita (:443 su
    // https): la forma normalizzata la omette in entrambi i casi.
    port: uri.hasPort ? uri.port : null,
    pathSegments: segments.isEmpty ? null : segments,
  ).toString();
}

bool _isLoopbackHost(String host) {
  return host == 'localhost' || host == '127.0.0.1' || host == '::1';
}
