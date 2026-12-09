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

/// Rimuove le slash finali e valida schema, host e componenti.
/// Lancia [ServerUrlException] con il motivo specifico, così ogni chiamante
/// mantiene le proprie eccezioni e i propri messaggi.
String cleanServerUrl(String baseUrl) {
  var url = baseUrl.trim();
  while (url.endsWith('/')) {
    url = url.substring(0, url.length - 1);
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
  if (uri.scheme == 'http' && !_isLoopbackHost(uri.host)) {
    throw const ServerUrlException(ServerUrlProblem.insecure);
  }
  return url;
}

bool _isLoopbackHost(String host) {
  final h = host.toLowerCase();
  return h == 'localhost' || h == '127.0.0.1' || h == '::1';
}
