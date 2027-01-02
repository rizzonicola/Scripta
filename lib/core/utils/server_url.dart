/// Validazione condivisa dell'URL di un server (sync e trasferimento blob).
///
/// PERCHÉ esiste: la regola è di sicurezza — il token viaggia in un header
/// `Authorization`, quindi http in chiaro è ammesso solo verso il loopback
/// o verso la rete privata locale (issue #11), mai verso host pubblici o
/// nomi arbitrari. Una sola implementazione evita che sync e blob
/// divergano, e la stessa classificazione alimenta l'avviso UI
/// ([isLanHttpServerUrl]).
enum ServerUrlProblem { scheme, components, insecure }

class ServerUrlException implements Exception {
  const ServerUrlException(this.problem);
  final ServerUrlProblem problem;
}

/// Classificazione dell'host ai fini della regola http in chiaro.
enum _HostKind {
  /// localhost, 127.0.0.1, ::1: il traffico non lascia la macchina.
  loopback,

  /// Rete privata/link-locale (vedi [_classifyHost]): http ammesso, ma
  /// token e note viaggiano non cifrati sulla LAN — la UI deve avvisare.
  lan,

  /// Tutto il resto: http rifiutato.
  other,
}

/// Valida schema, host e componenti e restituisce la forma NORMALIZZATA
/// dell'URL (SEC-14), così URL validato, URL usato nelle richieste e
/// URL-chiave coincidono: schema e host minuscoli, porta di default
/// rimossa, punto finale dell'host rimosso, segmenti `.`/`..` risolti,
/// slash duplicate e finali eliminate, percent-encoding canonico.
/// Lancia [ServerUrlException] con il motivo specifico, così ogni
/// chiamante mantiene le proprie eccezioni e i propri messaggi.
///
/// Regola http: ammesso solo verso loopback o rete privata locale
/// (IPv4 10/8, 172.16/12, 192.168/16, 169.254/16, CGNAT 100.64/10;
/// IPv6 ULA fc00::/7 e link-local fe80::/10; hostname `.local`,
/// `.home.arpa` e MagicDNS Tailscale `.ts.net`). https è ammesso verso
/// qualsiasi host valido.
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
  // Uri.tryParse accetta una porta oltre il range degli int e un
  // percent-encoding non UTF-8 nel path, ma la lettura di uri.port e
  // uri.pathSegments lancia FormatException: per i chiamanti sono
  // componenti non valide come le altre, non un errore da propagare
  // (la UI cattura solo ServerUrlException). host e userInfo invece
  // non decodificano nulla e non lanciano. Il try copre anche la
  // ricostruzione finale, così nessun FormatException su input utente
  // esce da qui.
  try {
    if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) {
      throw const ServerUrlException(ServerUrlProblem.components);
    }
    final host = _normalizeHost(uri.host);
    if (host.isEmpty) {
      throw const ServerUrlException(ServerUrlProblem.scheme);
    }
    if (uri.scheme == 'http' && _classifyHost(host) == _HostKind.other) {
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
  } on FormatException {
    throw const ServerUrlException(ServerUrlProblem.components);
  }
}

/// True se [url] è un URL http verso la rete privata locale (non
/// loopback): è il caso in cui la UI deve mostrare l'avviso di
/// connessione non cifrata. Classifica solo schema e host, senza
/// validare le altre componenti, così l'avviso può comparire mentre
/// l'utente sta ancora digitando; la validazione completa resta
/// [cleanServerUrl].
///
/// Divergenza voluta da [cleanServerUrl]: può restituire true anche per
/// URL che [cleanServerUrl] rifiuta per altre componenti (userinfo,
/// query, fragment, porta fuori range) — mostrare l'avviso su un URL
/// ancora incompleto o invalido è innocuo. Mai il contrario: ogni URL
/// http LAN accettato da [cleanServerUrl] restituisce true qui, quindi
/// l'avviso non può mancare su una connessione davvero ammessa.
bool isLanHttpServerUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.scheme != 'http' || uri.host.isEmpty) return false;
  return _classifyHost(_normalizeHost(uri.host)) == _HostKind.lan;
}

/// True se [url] punta a un indirizzo della rete locale fisica, con
/// qualsiasi schema: è il perimetro della Local Network Protection di
/// Android 17 (targetSdk 37), che senza il permesso runtime
/// `ACCESS_LOCAL_NETWORK` lascia le connessioni TCP verso la LAN in
/// timeout silenzioso — anche in https, anche via dart:io.
///
/// Divergenze volute da [_classifyHost]: CGNAT 100.64/10 e `.ts.net`
/// sono esclusi. In pratica sono indirizzi di VPN (NetBird/Tailscale),
/// il cui traffico non passa da un'interfaccia locale broadcast e non
/// è gated: chiedere il permesso a chi sincronizza via VPN sarebbe un
/// prompt inutile, e un rifiuto non deve bloccare una rotta che
/// funziona senza. Resta scoperto il caso raro di una LAN fisica
/// numerata in 100.64/10: lì il sintomo resta il timeout generico.
bool isLocalNetworkServerUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null ||
      !(uri.scheme == 'http' || uri.scheme == 'https') ||
      uri.host.isEmpty) {
    return false;
  }
  final host = _normalizeHost(uri.host);
  if (host.endsWith('.ts.net')) return false;
  final ipv4 = _parseCanonicalIpv4(host);
  if (ipv4 != null && ipv4[0] == 100 && ipv4[1] >= 64 && ipv4[1] <= 127) {
    return false; // CGNAT: rotta VPN, vedi sopra.
  }
  return _classifyHost(host) == _HostKind.lan;
}

/// Host minuscolo senza punto finale. Uri.parse minuscolizza già l'host,
/// ma non toglie il punto finale (`nas.local.` resta tale): qui lo
/// togliamo una volta sola, così `nas.local..` non diventa valido.
String _normalizeHost(String host) {
  var normalized = host.toLowerCase();
  if (normalized.endsWith('.')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}

/// Classifica un host già normalizzato da [_normalizeHost].
///
/// Attenzione alle forme ambigue: Uri.parse NON le normalizza (verificato
/// empiricamente: `2130706433`, `0x7f000001`, `0177.0.0.1`,
/// `192.168.001.1`, `192.168.1` restano verbatim in `uri.host`), ma il
/// resolver di sistema potrebbe interpretarle come indirizzi IP. Perciò
/// un IPv4 è riconosciuto solo nella forma canonica a 4 ottetti decimali
/// senza zeri leading: ogni altra forma numerica cade in
/// [_HostKind.other] e http viene rifiutato.
_HostKind _classifyHost(String host) {
  if (host == 'localhost') return _HostKind.loopback;
  if (host.contains(':')) return _classifyIpv6(host);
  final ipv4 = _parseCanonicalIpv4(host);
  if (ipv4 != null) return _classifyIpv4(ipv4);
  if (_isLocalHostname(host)) return _HostKind.lan;
  return _HostKind.other;
}

_HostKind _classifyIpv4(List<int> octets) {
  final a = octets[0];
  final b = octets[1];
  if (a == 127 && b == 0 && octets[2] == 0 && octets[3] == 1) {
    return _HostKind.loopback;
  }
  final isLan =
      a == 10 || // 10/8
      (a == 172 && b >= 16 && b <= 31) || // 172.16/12
      (a == 192 && b == 168) || // 192.168/16
      (a == 169 && b == 254) || // 169.254/16 link-local
      (a == 100 && b >= 64 && b <= 127); // 100.64/10 CGNAT (Tailscale)
  return isLan ? _HostKind.lan : _HostKind.other;
}

/// IPv4 solo in forma canonica: 4 ottetti decimali, niente zeri leading
/// (salvo l'ottetto `0` stesso), valori 0–255. Restituisce null per
/// qualsiasi altra forma, incluse quelle ambigue che alcuni resolver
/// accetterebbero (intero singolo, esadecimale, ottale, forme corte).
List<int>? _parseCanonicalIpv4(String host) {
  final parts = host.split('.');
  if (parts.length != 4) return null;
  final octets = <int>[];
  for (final part in parts) {
    if (part.isEmpty || part.length > 3) return null;
    if (part.length > 1 && part.startsWith('0')) return null;
    for (final unit in part.codeUnits) {
      if (unit < 0x30 || unit > 0x39) return null; // solo cifre 0-9
    }
    final value = int.parse(part);
    if (value > 255) return null;
    octets.add(value);
  }
  return octets;
}

_HostKind _classifyIpv6(String host) {
  // Zone id (`fe80::1%eth0`, che Uri.parse rende `fe80::1%25eth0`) e
  // future-literal (`[v1.fe80::]`, host con parentesi) rifiutati: mai
  // accettati in silenzio, dart:io non li gestisce in modo affidabile.
  if (host.contains('%') || host.contains('[') || host.contains(']')) {
    return _HostKind.other;
  }
  final groups = _parseIpv6Groups(host);
  if (groups == null) return _HostKind.other;
  final isLoopback =
      groups.sublist(0, 7).every((group) => group == 0) && groups[7] == 1;
  if (isLoopback) return _HostKind.loopback;
  final first = groups[0];
  final isLan =
      (first >= 0xfc00 && first <= 0xfdff) || // fc00::/7 ULA
      (first >= 0xfe80 && first <= 0xfebf); // fe80::/10 link-local
  return isLan ? _HostKind.lan : _HostKind.other;
}

/// Espande un IPv6 letterale nei suoi 8 gruppi da 16 bit, o null se la
/// forma non è valida. Uri.parse rifiuta già gli IPv6 malformati, ma la
/// classificazione non deve dipendere da quel dettaglio: qui la forma è
/// riverificata per intero, inclusa la coda IPv4 incorporata
/// (`fd00::192.168.0.1`), che deve essere canonica.
List<int>? _parseIpv6Groups(String host) {
  final halves = host.split('::');
  if (halves.length > 2) return null;

  List<int>? parseSide(String side, {required bool allowIpv4Tail}) {
    if (side.isEmpty) return const [];
    final parts = side.split(':');
    final groups = <int>[];
    for (var i = 0; i < parts.length; i++) {
      final part = parts[i];
      if (allowIpv4Tail && i == parts.length - 1 && part.contains('.')) {
        final ipv4 = _parseCanonicalIpv4(part);
        if (ipv4 == null) return null;
        groups.add((ipv4[0] << 8) | ipv4[1]);
        groups.add((ipv4[2] << 8) | ipv4[3]);
        continue;
      }
      if (part.isEmpty || part.length > 4) return null;
      final value = int.tryParse(part, radix: 16);
      // tryParse accetta anche segno e spazi: riverifica le cifre.
      if (value == null ||
          part.codeUnits.any(
            (unit) =>
                !(unit >= 0x30 && unit <= 0x39) && // 0-9
                !(unit >= 0x61 && unit <= 0x66), // a-f (host minuscolo)
          )) {
        return null;
      }
      groups.add(value);
    }
    return groups;
  }

  if (halves.length == 1) {
    final groups = parseSide(host, allowIpv4Tail: true);
    return (groups != null && groups.length == 8) ? groups : null;
  }
  final head = parseSide(halves[0], allowIpv4Tail: false);
  final tail = parseSide(halves[1], allowIpv4Tail: true);
  if (head == null || tail == null) return null;
  // `::` deve comprimere almeno un gruppo di zeri.
  final missing = 8 - head.length - tail.length;
  if (missing < 1) return null;
  return [...head, ...List.filled(missing, 0), ...tail];
}

/// Hostname di rete locale: suffisso `.local` (mDNS), `.home.arpa`
/// (RFC 8375) o `.ts.net` (MagicDNS Tailscale: nomi interni alla
/// tailnet, risolti verso indirizzi 100.64/10) con almeno un'etichetta
/// prima, etichette LDH valide (lettere, cifre, trattini interni).
/// Così `evil-local.com`, `local.evil.com`, `foo.local.evil.com`,
/// `xhome.arpa`, `home.arpa` nudo, `.local`, `a..local`, `ts.net` nudo,
/// `evilts.net` e `ts.net.evil.com` restano fuori.
///
/// `netbird.cloud` è rifiutato di proposito: a differenza di `.ts.net`
/// è un dominio pubblico registrabile, quindi ammetterlo allargherebbe
/// il perimetro a nomi che chiunque può controllare. NetBird resta
/// coperto via IP dal range CGNAT 100.64/10, come WireGuard quando
/// l'indirizzo del peer è in un range privato ammesso.
bool _isLocalHostname(String host) {
  const suffixes = ['.local', '.home.arpa', '.ts.net'];
  String? prefix;
  for (final suffix in suffixes) {
    if (host.endsWith(suffix)) {
      prefix = host.substring(0, host.length - suffix.length);
      break;
    }
  }
  if (prefix == null) return false;
  if (prefix.isEmpty || host.length > 253) return false;
  for (final label in prefix.split('.')) {
    if (label.isEmpty || label.length > 63) return false;
    if (label.startsWith('-') || label.endsWith('-')) return false;
    for (final unit in label.codeUnits) {
      final isLetter = unit >= 0x61 && unit <= 0x7a; // a-z (minuscolo)
      final isDigit = unit >= 0x30 && unit <= 0x39;
      if (!isLetter && !isDigit && unit != 0x2d) return false; // '-'
    }
  }
  return true;
}
