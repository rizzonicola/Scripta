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
///
/// [allowHttpServerName] è l'opt-in esplicito dell'utente (switch
/// "Blocca HTTP non cifrato verso nomi di server" disattivato dopo
/// avvisi rossi): ammette anche un nome di server arbitrario
/// (`nas.casa`) in http. NON è un'autorizzazione di rete: chi chiama
/// deve prima verificare via DNS che il nome risolva SOLO a indirizzi
/// privati/locali (gate unico in `LocalNetworkPermissionService`,
/// fail-closed). Qui si garantisce solo la forma: mai un IP numerico
/// pubblico, mai una forma numerica ambigua che un resolver potrebbe
/// interpretare come indirizzo — quelli restano rifiutati sempre.
String cleanServerUrl(String baseUrl, {bool allowHttpServerName = false}) {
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
    if (uri.scheme == 'http' &&
        _classifyHost(host) == _HostKind.other &&
        !(allowHttpServerName && _isServerName(host))) {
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
bool isLanHttpServerUrl(String url, {bool allowHttpServerName = false}) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.scheme != 'http' || uri.host.isEmpty) return false;
  final host = _normalizeHost(uri.host);
  if (_classifyHost(host) == _HostKind.lan) return true;
  // Nome di server ammesso dall'opt-in: stesso avviso non cifrato,
  // anche se risolvesse a loopback (dalla stringa non si sa, e le
  // credenziali partono comunque in chiaro verso quel nome).
  return allowHttpServerName &&
      _classifyHost(host) == _HostKind.other &&
      _isServerName(host);
}

/// Hostname http da risolvere via DNS prima di qualsiasi richiesta,
/// o null se la risoluzione non serve: è il perimetro dell'opt-in
/// [cleanServerUrl] `allowHttpServerName`. Null per https, loopback,
/// rete locale già classificata dalla stringa (IP privati, `.local`,
/// `.home.arpa`, `.ts.net`) e per le forme che restano rifiutate
/// sempre (IP pubblico, numeriche ambigue): quelle non devono mai
/// arrivare alla risoluzione, che non può riabilitarle.
String? httpServerNameHost(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.scheme != 'http' || uri.host.isEmpty) return null;
  final host = _normalizeHost(uri.host);
  if (host.isEmpty || _classifyHost(host) != _HostKind.other) return null;
  return _isServerName(host) ? host : null;
}

/// True se [host] (già normalizzato) è un nome di server risolvibile
/// via DNS e non una forma numerica: etichette di lettere, cifre,
/// trattini interni e underscore (comune nei nomi LAN, `nas_casa`),
/// almeno una lettera in tutto il nome. Esclude IP canonici e forme
/// ambigue (`3232235521`, `192.168.001.1`, `192.168.1`, `0x7f000001`:
/// etichette tutte numeriche/esadecimali senza lettera vera, o ultima
/// etichetta tutta cifre come nelle forme corte) che un resolver di
/// sistema potrebbe interpretare come indirizzi con regole diverse
/// dalle nostre.
bool _isServerName(String host) {
  if (host.isEmpty || host.length > 253 || host.contains(':')) return false;
  var hasLetter = false;
  final labels = host.split('.');
  for (final label in labels) {
    if (label.isEmpty || label.length > 63) return false;
    if (label.startsWith('-') || label.endsWith('-')) return false;
    for (final unit in label.codeUnits) {
      final isLetter = unit >= 0x61 && unit <= 0x7a; // a-z (minuscolo)
      final isDigit = unit >= 0x30 && unit <= 0x39;
      if (isLetter) hasLetter = true;
      if (!isLetter && !isDigit && unit != 0x2d && unit != 0x5f) {
        return false; // solo LDH + underscore
      }
    }
  }
  if (!hasLetter) return false;
  // Forma esadecimale singola (`0x7f000001`): alcuni resolver la
  // leggono come indirizzo, nonostante contenga lettere.
  if (labels.length == 1 &&
      host.startsWith('0x') &&
      host.length > 2 &&
      host
          .substring(2)
          .codeUnits
          .every(
            (unit) =>
                (unit >= 0x30 && unit <= 0x39) ||
                (unit >= 0x61 && unit <= 0x66),
          )) {
    return false;
  }
  // Ultima etichetta tutta cifre (`nas.123`, `192.168.1`): forma che
  // alcuni resolver trattano come indirizzo numerico, mai un nome.
  final last = labels.last;
  if (last.codeUnits.every((unit) => unit >= 0x30 && unit <= 0x39)) {
    return false;
  }
  return true;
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

/// Hostname https da risolvere via DNS per decidere se punta alla rete
/// locale fisica, o null se la risoluzione non serve.
///
/// PERCHÉ esiste: un hostname arbitrario (`nas.casa`, split-DNS) non è
/// classificabile dalla sola stringa — [isLocalNetworkServerUrl] lo
/// tratta come pubblico, ma se risolve verso un indirizzo privato la
/// Local Network Protection di Android 17 gated comunque la
/// connessione. Solo il gate del permesso risolve: è un controllo UX
/// (prompt o messaggio esplicito invece del timeout silenzioso), non
/// un confine di sicurezza, e la connessione vera resta applicata dal
/// sistema operativo.
///
/// Solo https: per http verso un nome vale [httpServerNameHost], con
/// regole opposte (fail-closed, opt-in esplicito) perché lì la
/// risoluzione è un confine di sicurezza, non solo un gate UX.
///
/// Null anche per host già classificati senza DNS: `localhost`,
/// letterali IPv4 canonici e IPv6 (locali, pubblici, loopback o CGNAT
/// che siano), hostname locali validi `.local`/`.home.arpa` (già
/// [isLocalNetworkServerUrl]) e `.ts.net` (VPN, mai gated). Tutto il
/// resto va risolto, incluse etichette singole (`nas`) e forme
/// numeriche ambigue (`3232235521`, `192.168.001.1`) che il resolver
/// di sistema potrebbe interpretare come indirizzi.
String? localNetworkResolutionHost(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return null;
  final host = _normalizeHost(uri.host);
  if (host.isEmpty || host == 'localhost') return null;
  if (host.contains(':')) return null; // Letterale IPv6.
  if (_parseCanonicalIpv4(host) != null) return null;
  if (host.endsWith('.ts.net')) return null;
  if (_isLocalHostname(host)) return null; // .local/.home.arpa validi.
  return host;
}

/// True se un indirizzo risolto via DNS ([rawAddress] di
/// `InternetAddress`, 4 o 16 byte) è della rete locale fisica ai fini
/// della Local Network Protection: IPv4 10/8, 172.16/12, 192.168/16,
/// 169.254/16; IPv6 ULA fc00::/7 e link-local fe80::/10; IPv4-mapped
/// (`::ffff:a.b.c.d`) ricondotto alla regola IPv4.
///
/// Divergenze volute da [_classifyHost]: CGNAT 100.64/10 è escluso
/// (rotta VPN, come in [isLocalNetworkServerUrl]) e il loopback è
/// escluso per intero (127/8 e ::1: il traffico non lascia la
/// macchina e non è gated). Pubblici, globali, multicast, unspecified,
/// riservati e NAT64 (`64:ff9b::/96`) non sono locali. Lunghezze
/// diverse da 4/16 e byte fuori range non sono locali.
bool isLocalNetworkResolvedAddress(List<int> rawAddress) {
  for (final byte in rawAddress) {
    if (byte < 0 || byte > 255) return false;
  }
  if (rawAddress.length == 4) return _isLocalResolvedIpv4(rawAddress);
  if (rawAddress.length != 16) return false;
  // IPv4-mapped ::ffff:a.b.c.d: stessa regola dell'IPv4 incorporato.
  final isMapped =
      rawAddress.sublist(0, 10).every((byte) => byte == 0) &&
      rawAddress[10] == 0xff &&
      rawAddress[11] == 0xff;
  if (isMapped) return _isLocalResolvedIpv4(rawAddress.sublist(12));
  final first = rawAddress[0];
  final second = rawAddress[1];
  return first == 0xfc || // fc00::/7 ULA (fc00–fdff)
      first == 0xfd ||
      (first == 0xfe && second >= 0x80 && second <= 0xbf); // fe80::/10
}

/// True se un indirizzo risolto via DNS è privato/locale ai fini
/// dell'opt-in http verso nomi di server: come
/// [isLocalNetworkResolvedAddress] più CGNAT 100.64/10 (rotta VPN,
/// già ammessa in http per IP numerico) e loopback (127/8, ::1: il
/// traffico non lascia la macchina). Pubblici, multicast, riservati,
/// unspecified, documentazione e NAT64 restano fuori: un nome che
/// risolve anche a uno solo di questi viene rifiutato per intero.
bool isPrivateResolvedAddress(List<int> rawAddress) {
  for (final byte in rawAddress) {
    if (byte < 0 || byte > 255) return false;
  }
  if (rawAddress.length == 4) return _isPrivateResolvedIpv4(rawAddress);
  if (rawAddress.length != 16) return false;
  final isMapped =
      rawAddress.sublist(0, 10).every((byte) => byte == 0) &&
      rawAddress[10] == 0xff &&
      rawAddress[11] == 0xff;
  if (isMapped) return _isPrivateResolvedIpv4(rawAddress.sublist(12));
  final isLoopback =
      rawAddress.sublist(0, 15).every((byte) => byte == 0) &&
      rawAddress[15] == 1;
  return isLoopback || isLocalNetworkResolvedAddress(rawAddress);
}

bool _isPrivateResolvedIpv4(List<int> octets) {
  final a = octets[0];
  final b = octets[1];
  return a == 127 || // 127/8 loopback
      (a == 100 && b >= 64 && b <= 127) || // 100.64/10 CGNAT
      _isLocalResolvedIpv4(octets);
}

/// Range IPv4 della rete locale fisica, senza CGNAT (vedi
/// [isLocalNetworkResolvedAddress]).
bool _isLocalResolvedIpv4(List<int> octets) {
  final a = octets[0];
  final b = octets[1];
  return a == 10 || // 10/8
      (a == 172 && b >= 16 && b <= 31) || // 172.16/12
      (a == 192 && b == 168) || // 192.168/16
      (a == 169 && b == 254); // 169.254/16 link-local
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
