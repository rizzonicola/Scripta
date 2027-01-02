import 'dart:io' show InternetAddress;

import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/utils/server_url.dart';

/// http verso [host] deve essere accettato (con la forma normalizzata).
void expectHttpAccepted(String host) {
  expect(
    cleanServerUrl('http://$host:8080'),
    'http://$host:8080',
    reason: host,
  );
}

/// http verso [host] deve essere rifiutato come non sicuro.
void expectHttpInsecure(String host) {
  expect(
    () => cleanServerUrl('http://$host:8080'),
    throwsA(
      isA<ServerUrlException>().having(
        (e) => e.problem,
        'problem',
        ServerUrlProblem.insecure,
      ),
    ),
    reason: host,
  );
}

void main() {
  test('normalizza le slash finali e accetta https', () {
    expect(
      cleanServerUrl(' https://notes.example.com/// '),
      'https://notes.example.com',
    );
  });

  test('http è ammesso verso il loopback, rifiutato verso host pubblici', () {
    expect(cleanServerUrl('http://localhost:8080'), 'http://localhost:8080');
    expect(cleanServerUrl('http://127.0.0.1:8080'), 'http://127.0.0.1:8080');
    expect(cleanServerUrl('http://[::1]:8080'), 'http://[::1]:8080');
    // Forma espansa dello stesso loopback IPv6.
    expect(
      cleanServerUrl('http://[0:0:0:0:0:0:0:1]:8080'),
      'http://[0:0:0:0:0:0:0:1]:8080',
    );
    expectHttpInsecure('notes.example.com');
    expectHttpInsecure('8.8.8.8');
    // Solo 127.0.0.1 è loopback: il resto di 127/8 resta fuori.
    expectHttpInsecure('127.0.0.2');
    expectHttpInsecure('0.0.0.0');
  });

  group('http in rete privata IPv4: confini di ogni range', () {
    test('10/8', () {
      expectHttpAccepted('10.0.0.0');
      expectHttpAccepted('10.255.255.255');
      expectHttpInsecure('9.255.255.255');
      expectHttpInsecure('11.0.0.0');
    });

    test('172.16/12', () {
      expectHttpAccepted('172.16.0.0');
      expectHttpAccepted('172.31.255.255');
      expectHttpInsecure('172.15.255.255');
      expectHttpInsecure('172.32.0.0');
    });

    test('192.168/16', () {
      expectHttpAccepted('192.168.0.0');
      expectHttpAccepted('192.168.255.255');
      expectHttpInsecure('192.167.255.255');
      expectHttpInsecure('192.169.0.0');
    });

    test('169.254/16 link-local', () {
      expectHttpAccepted('169.254.0.0');
      expectHttpAccepted('169.254.255.255');
      expectHttpInsecure('169.253.255.255');
      expectHttpInsecure('169.255.0.0');
    });

    test('100.64/10 CGNAT', () {
      expectHttpAccepted('100.64.0.0');
      expectHttpAccepted('100.127.255.255');
      expectHttpInsecure('100.63.255.255');
      expectHttpInsecure('100.128.0.0');
    });

    test('punto finale e maiuscole normalizzati anche in LAN', () {
      expect(
        cleanServerUrl('http://192.168.1.10.:8080'),
        'http://192.168.1.10:8080',
      );
      expect(cleanServerUrl('HTTP://NAS.LOCAL.:8080'), 'http://nas.local:8080');
    });
  });

  group('http in rete privata IPv6', () {
    test('ULA fc00::/7 e link-local fe80::/10 dentro', () {
      expectHttpAccepted('[fc00::1]');
      expectHttpAccepted('[fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff]');
      expectHttpAccepted('[fd00::192.168.0.1]');
      expectHttpAccepted('[fe80::1]');
      expectHttpAccepted('[febf::1]');
    });

    test('fuori dai range', () {
      expectHttpInsecure('[fbff::1]'); // appena sotto fc00::/7
      expectHttpInsecure('[fe00::1]'); // tra ULA e link-local
      expectHttpInsecure('[fe7f::1]'); // appena sotto fe80::/10
      expectHttpInsecure('[fec0::1]'); // site-local deprecato, fuori
      expectHttpInsecure('[2001:db8::1]'); // globale
      expectHttpInsecure('[::]'); // non specificato
      // IPv4-mapped pubblico: fuori allowlist come l'IPv4 incorporato.
      expectHttpInsecure('[::ffff:8.8.8.8]');
      expectHttpInsecure('[::ffff:172.32.0.1]');
    });

    test('IPv4-mapped privato/loopback: locale come l\'IPv4 incorporato', () {
      expectHttpAccepted('[::ffff:192.168.0.1]');
      expectHttpAccepted('[::ffff:c0a8:0001]');
      expectHttpAccepted('[::ffff:10.0.0.1]');
      expectHttpAccepted('[::ffff:100.64.0.1]'); // CGNAT
      expectHttpAccepted('[::ffff:127.0.0.1]'); // loopback
      expect(
        isUnencryptedHttpServerUrl('http://[::ffff:192.168.0.1]:8080'),
        isTrue,
      );
      expect(
        isUnencryptedHttpServerUrl('http://[::ffff:127.0.0.1]:8080'),
        isFalse,
        reason: 'loopback: nessun avviso',
      );
      expect(isLocalNetworkServerUrl('http://[::ffff:192.168.0.1]'), isTrue);
      expect(
        isLocalNetworkServerUrl('http://[::ffff:100.64.0.1]'),
        isFalse,
        reason: 'CGNAT mapped: rotta VPN, nessun permesso',
      );
      expect(isLocalNetworkServerUrl('http://[::ffff:127.0.0.1]'), isFalse);
    });

    test('zone id rifiutato, mai accettato in silenzio', () {
      expectHttpInsecure('[fe80::1%eth0]');
      expectHttpInsecure('[fe80::1%25eth0]');
      expectHttpInsecure('[fd00::1%eth0]');
    });
  });

  group('http verso hostname locali .local / .home.arpa / .ts.net', () {
    test('suffissi veri con almeno un\'etichetta prima', () {
      expectHttpAccepted('nas.local');
      expectHttpAccepted('sub.nas.local');
      expectHttpAccepted('server.home.arpa');
      expectHttpAccepted('a.b.home.arpa');
      expectHttpAccepted('my-server-1.local');
      expectHttpAccepted('1234.local');
      // MagicDNS Tailscale.
      expectHttpAccepted('macchina.tailnet.ts.net');
      expectHttpAccepted('macchina.ts.net');
    });

    test('suffissi simili ma diversi rifiutati', () {
      expectHttpInsecure('evil-local.com');
      expectHttpInsecure('local.evil.com');
      expectHttpInsecure('foo.local.evil.com');
      expectHttpInsecure('xhome.arpa');
      expectHttpInsecure('home.arpa'); // nudo, senza etichetta
      expectHttpInsecure('local'); // etichetta singola
      expectHttpInsecure('.local'); // etichetta vuota prima del suffisso
      expectHttpInsecure('a..local'); // etichetta vuota interna
      expectHttpInsecure('nas.local..'); // doppio punto finale
      expectHttpInsecure('-nas.local');
      expectHttpInsecure('nas-.local');
      expectHttpInsecure('nas_.local');
      expectHttpInsecure('router.lan');
      expectHttpInsecure('server.home');
      expectHttpInsecure('10.0.0.1.nip.io');
      // Falsi MagicDNS.
      expectHttpInsecure('ts.net'); // nudo, senza etichetta
      expectHttpInsecure('evilts.net');
      expectHttpInsecure('ts.net.evil.com');
      expectHttpInsecure('macchina.tailnet.ts.net.evil.com');
      // netbird.cloud è un dominio pubblico registrabile: rifiutato di
      // proposito, NetBird è coperto via IP dal range 100.64/10.
      expectHttpInsecure('macchina.netbird.cloud');
      expectHttpInsecure('netbird.cloud');
    });
  });

  test('forme IPv4 ambigue rifiutate: solo 4 ottetti canonici', () {
    // Uri.parse lascia queste forme verbatim nell'host, ma un resolver
    // potrebbe interpretarle come indirizzi: nessuna deve passare.
    for (final host in [
      '2130706433', // 127.0.0.1 come intero singolo
      '3232235521', // 192.168.0.1 come intero singolo
      '0x7f000001', // esadecimale
      '0xc0a80001',
      '0x7f.1',
      '0177.0.0.1', // ottale / zeri leading
      '0300.0250.0.1', // 192.168.0.1 in ottale
      '192.168.001.1',
      '192.168.01.1',
      '192.168.0.01',
      '127.000.0.1',
      '00.0.0.0',
      '192.168.1', // forme corte
      '192.168',
      '10.1',
      '127.1',
      '256.168.0.1', // ottetto fuori range
      '192.168.0.256',
      '192.168.0.1.5', // 5 parti
    ]) {
      expectHttpInsecure(host);
    }
  });

  test('https invariato: qualsiasi host valido, anche pubblico', () {
    expect(
      cleanServerUrl('https://notes.example.com:8443'),
      'https://notes.example.com:8443',
    );
    expect(cleanServerUrl('https://8.8.8.8'), 'https://8.8.8.8');
    expect(
      cleanServerUrl('https://192.168.1.10:8443'),
      'https://192.168.1.10:8443',
    );
    expect(cleanServerUrl('https://[2001:db8::1]'), 'https://[2001:db8::1]');
  });

  group('isUnencryptedHttpServerUrl (avviso UI)', () {
    test('true per http non-loopback in allowlist locale', () {
      expect(isUnencryptedHttpServerUrl('http://192.168.1.10:8080'), isTrue);
      expect(isUnencryptedHttpServerUrl('http://nas.local'), isTrue);
      expect(
        isUnencryptedHttpServerUrl('http://server.home.arpa:8080'),
        isTrue,
      );
      expect(
        isUnencryptedHttpServerUrl('http://macchina.tailnet.ts.net:8080'),
        isTrue,
      );
      expect(isUnencryptedHttpServerUrl('http://[fd00::1]:8080'), isTrue);
      expect(isUnencryptedHttpServerUrl('http://100.100.1.2:8080'), isTrue);
    });

    test('false per https, loopback, pubblici e forme ambigue', () {
      expect(isUnencryptedHttpServerUrl('https://192.168.1.10:8443'), isFalse);
      expect(isUnencryptedHttpServerUrl('http://localhost:8080'), isFalse);
      expect(isUnencryptedHttpServerUrl('http://127.0.0.1:8080'), isFalse);
      expect(isUnencryptedHttpServerUrl('http://[::1]:8080'), isFalse);
      expect(isUnencryptedHttpServerUrl('http://notes.example.com'), isFalse);
      expect(isUnencryptedHttpServerUrl('http://8.8.8.8'), isFalse);
      expect(isUnencryptedHttpServerUrl('http://192.168.001.1'), isFalse);
      expect(
        isUnencryptedHttpServerUrl('http://macchina.netbird.cloud'),
        isFalse,
      );
      expect(isUnencryptedHttpServerUrl('http://[fe80::1%eth0]'), isFalse);
      expect(isUnencryptedHttpServerUrl(''), isFalse);
      expect(isUnencryptedHttpServerUrl('non un url'), isFalse);
    });

    test('fuori allowlist: avviso solo con opt-in e forma valida', () {
      for (final url in [
        'http://notes.example.com',
        'http://8.8.8.8:8080',
        'http://[2001:db8::1]:8080',
        'http://[::ffff:8.8.8.8]:8080',
        'http://nas.casa:8080',
      ]) {
        expect(isUnencryptedHttpServerUrl(url), isFalse, reason: url);
        expect(
          isUnencryptedHttpServerUrl(url, allowHttpOutsideLocalAllowlist: true),
          isTrue,
          reason: url,
        );
      }
      // Ambigui: nessun avviso nemmeno con opt-in (rifiutati sempre).
      for (final url in [
        'http://192.168.001.1',
        'http://3232235521',
        'http://[fe80::1%eth0]',
      ]) {
        expect(
          isUnencryptedHttpServerUrl(url, allowHttpOutsideLocalAllowlist: true),
          isFalse,
          reason: url,
        );
      }
      // Loopback resta senza avviso in ogni caso.
      expect(
        isUnencryptedHttpServerUrl(
          'http://127.0.0.1:8080',
          allowHttpOutsideLocalAllowlist: true,
        ),
        isFalse,
      );
    });
  });

  group('opt-in fuori allowlist (restrizione disattivata)', () {
    test('pubblico numerico e hostname ammessi solo con opt-in', () {
      for (final host in [
        'notes.example.com',
        '8.8.8.8',
        '127.0.0.2',
        '0.0.0.0',
        '[2001:db8::1]',
        '[::ffff:8.8.8.8]',
        'nas.casa',
        'macchina.netbird.cloud',
      ]) {
        expectHttpInsecure(host);
        expect(
          cleanServerUrl(
            'http://$host:8080',
            allowHttpOutsideLocalAllowlist: true,
          ),
          'http://$host:8080',
          reason: host,
        );
        expect(isHttpOutsideLocalAllowlist('http://$host:8080'), isTrue);
        expect(
          isValidHttpOutsideLocalAllowlistUrl('http://$host:8080'),
          isTrue,
          reason: host,
        );
      }
    });

    test('ambigui e componenti invalide rifiutati anche con opt-in', () {
      for (final url in [
        'http://3232235521:8080',
        'http://0x7f000001:8080',
        'http://192.168.001.1:8080',
        'http://192.168.1:8080',
        'http://0177.0.0.1:8080',
        'http://nas.123:8080',
        'http://999.999.999.999:8080',
        'http://[fe80::1%eth0]:8080',
        'http://[2001:db8::1%eth0]:8080',
        'http://user:pass@notes.example.com:8080',
        'http://notes.example.com:8080?x=1',
        'http://notes.example.com:8080#frag',
        'http://notes.example.com:0',
        'http://notes.example.com:99999',
        r'http://notes.example.com\admin',
        'http://notes .example.com',
      ]) {
        expect(
          () => cleanServerUrl(url, allowHttpOutsideLocalAllowlist: true),
          throwsA(isA<ServerUrlException>()),
          reason: url,
        );
        expect(isValidHttpOutsideLocalAllowlistUrl(url), isFalse, reason: url);
      }
    });

    test('isHttpOutsideLocalAllowlist: solo http fuori allowlist', () {
      for (final url in [
        'https://notes.example.com',
        'http://localhost:8080',
        'http://127.0.0.1:8080',
        'http://[::1]:8080',
        'http://192.168.1.10:8080',
        'http://nas.local',
        'http://macchina.ts.net',
        'http://100.64.1.2',
        'http://[fd00::1]',
        'http://[::ffff:192.168.0.1]',
        '',
        'non un url',
      ]) {
        expect(isHttpOutsideLocalAllowlist(url), isFalse, reason: url);
      }
    });
  });

  test('SEC-14: restituisce la forma normalizzata coerente', () {
    // Schema/host minuscoli, porta di default rimossa, punto finale
    // dell'host rimosso: stessa origine, stessa stringa.
    expect(
      cleanServerUrl('HTTPS://Notes.Example.COM:443/'),
      'https://notes.example.com',
    );
    expect(
      cleanServerUrl('https://notes.example.com.'),
      'https://notes.example.com',
    );
    expect(cleanServerUrl('http://LOCALHOST.:80'), 'http://localhost');
    // Porta non di default conservata.
    expect(
      cleanServerUrl('https://notes.example.com:8443'),
      'https://notes.example.com:8443',
    );
    // Segmenti dot risolti, slash duplicate/finali eliminate.
    expect(
      cleanServerUrl('https://notes.example.com/a/../b//c/./d/'),
      'https://notes.example.com/b/c/d',
    );
    expect(
      cleanServerUrl('https://notes.example.com/%2e%2e/scripta'),
      'https://notes.example.com/scripta',
    );
    // Percent-encoding canonico: %2F resta dentro il segmento.
    expect(
      cleanServerUrl('https://notes.example.com/a%2fb'),
      'https://notes.example.com/a%2Fb',
    );
    expect(
      cleanServerUrl('https://notes.example.com/%7euser'),
      'https://notes.example.com/~user',
    );
    // IPv6 loopback resta in forma bracket.
    expect(cleanServerUrl('http://[::1]:8080/base/'), 'http://[::1]:8080/base');
  });

  test(
    'SEC-14: rifiuta controlli, backslash, spazi interni, porte assurde',
    () {
      for (final url in [
        r'https://notes.example.com\admin',
        'https://notes .example.com',
        'https://notes.example.com:0',
        'https://notes.example.com:99999',
        'https://notes.example.com/#',
      ]) {
        expect(
          () => cleanServerUrl(url),
          throwsA(isA<ServerUrlException>()),
          reason: url,
        );
      }
    },
  );

  test('porta overflow e percent-encoding non UTF-8: components, '
      'mai FormatException', () {
    // Uri.tryParse accetta questi URL, ma uri.port / uri.pathSegments
    // lanciano FormatException alla lettura: cleanServerUrl deve
    // tradurla, perché i chiamanti (UI inclusa) catturano solo
    // ServerUrlException.
    for (final url in [
      'http://192.168.1.1:99999999999999999999',
      'http://nas.local/%ff',
      'http://nas.local/%c3%28',
    ]) {
      expect(
        () => cleanServerUrl(url),
        throwsA(
          isA<ServerUrlException>().having(
            (e) => e.problem,
            'problem',
            ServerUrlProblem.components,
          ),
        ),
        reason: url,
      );
    }
  });

  test('rifiuta schemi e componenti non validi', () {
    expect(
      () => cleanServerUrl('ftp://notes.example.com'),
      throwsA(
        isA<ServerUrlException>().having(
          (e) => e.problem,
          'problem',
          ServerUrlProblem.scheme,
        ),
      ),
    );
    expect(
      () => cleanServerUrl('https://user:pass@notes.example.com'),
      throwsA(
        isA<ServerUrlException>().having(
          (e) => e.problem,
          'problem',
          ServerUrlProblem.components,
        ),
      ),
    );
    expect(
      () => cleanServerUrl('https://notes.example.com?token=x'),
      throwsA(
        isA<ServerUrlException>().having(
          (e) => e.problem,
          'problem',
          ServerUrlProblem.components,
        ),
      ),
    );
  });

  group('isLocalNetworkServerUrl (permesso rete locale Android 17)', () {
    test('LAN fisica: locale con qualsiasi schema', () {
      // Il caso riportato: timeout in LAN, ok via Cloudflare e NetBird.
      expect(isLocalNetworkServerUrl('http://192.168.1.128:8888/'), isTrue);
      expect(isLocalNetworkServerUrl('https://192.168.1.128:8888'), isTrue);
      expect(isLocalNetworkServerUrl('http://10.0.0.5:8080'), isTrue);
      expect(isLocalNetworkServerUrl('http://172.16.0.5:8080'), isTrue);
      expect(isLocalNetworkServerUrl('http://169.254.1.5:8080'), isTrue);
      expect(isLocalNetworkServerUrl('http://nas.local:8080'), isTrue);
      expect(isLocalNetworkServerUrl('https://nas.home.arpa'), isTrue);
      expect(isLocalNetworkServerUrl('http://[fd00::1]:8080'), isTrue);
      expect(isLocalNetworkServerUrl('http://[fe80::1]:8080'), isTrue);
    });

    test('VPN e pubblico: nessun permesso richiesto', () {
      // NetBird/Tailscale: interfaccia tunnel, non gated.
      expect(isLocalNetworkServerUrl('http://100.126.133.103:8888'), isFalse);
      expect(
        isLocalNetworkServerUrl('http://nas.tail1234.ts.net:8080'),
        isFalse,
      );
      expect(isLocalNetworkServerUrl('https://scripta-sr.poppi.cc'), isFalse);
      expect(isLocalNetworkServerUrl('https://notes.example.com'), isFalse);
      expect(isLocalNetworkServerUrl('http://8.8.8.8:8080'), isFalse);
    });

    test('loopback e input invalido: non locale', () {
      expect(isLocalNetworkServerUrl('http://127.0.0.1:8080'), isFalse);
      expect(isLocalNetworkServerUrl('http://localhost:8080'), isFalse);
      expect(isLocalNetworkServerUrl('http://[::1]:8080'), isFalse);
      expect(isLocalNetworkServerUrl(''), isFalse);
      expect(isLocalNetworkServerUrl('non un url'), isFalse);
      expect(isLocalNetworkServerUrl('ftp://192.168.1.5'), isFalse);
    });
  });

  group('localNetworkResolutionHost (hostname da risolvere)', () {
    test('hostname non classificato: normalizzato e da risolvere', () {
      expect(
        localNetworkResolutionHost('https://nas.casa:8443/dav'),
        'nas.casa',
      );
      expect(localNetworkResolutionHost('HTTPS://NAS.CASA.'), 'nas.casa');
      expect(
        localNetworkResolutionHost('https://notes.example.com'),
        'notes.example.com',
      );
      // Etichetta singola (split-DNS / search domain).
      expect(localNetworkResolutionHost('https://nas'), 'nas');
      expect(localNetworkResolutionHost('https://local'), 'local');
      // Suffissi locali in forma non valida: non classificati, si
      // risolvono (il DNS deciderà, fail-open nel servizio).
      expect(localNetworkResolutionHost('https://a..local'), 'a..local');
      expect(localNetworkResolutionHost('https://-nas.local'), '-nas.local');
      expect(localNetworkResolutionHost('https://home.arpa'), 'home.arpa');
      expect(localNetworkResolutionHost('https://ts.net'), 'ts.net');
    });

    test('forme numeriche ambigue https: da risolvere, mai classificate', () {
      // Il resolver di sistema potrebbe interpretarle come indirizzi:
      // solo la risoluzione dice dove puntano davvero.
      for (final host in [
        '3232235521', // 192.168.0.1 come intero singolo
        '0xc0a80001',
        '192.168.001.1',
        '192.168.1',
        '0177.0.0.1',
      ]) {
        expect(localNetworkResolutionHost('https://$host'), host, reason: host);
      }
    });

    test('già classificato senza DNS: null', () {
      for (final url in [
        'https://localhost:8443',
        'https://LOCALHOST.',
        'https://127.0.0.1',
        'https://8.8.8.8',
        'https://192.168.1.10:8443',
        'https://100.126.133.103', // CGNAT: VPN, mai gated
        'https://[::1]',
        'https://[fd00::1]',
        'https://[fe80::1]',
        'https://[2001:db8::1]',
        'https://[::ffff:192.168.0.1]',
        'https://nas.local',
        'https://sub.nas.local:8443',
        'https://server.home.arpa',
        'https://macchina.tail1234.ts.net',
        'https://macchina.ts.net',
      ]) {
        expect(localNetworkResolutionHost(url), isNull, reason: url);
      }
    });

    test('http: null con restrizione attiva, nome valido con opt-in', () {
      // Restrizione attiva (default): il gate rifiuta prima del DNS.
      expect(localNetworkResolutionHost('http://nas.casa:8080'), isNull);
      expect(localNetworkResolutionHost('http://notes.example.com'), isNull);
      // Restrizione spenta: il nome http si risolve solo per il gate
      // UX del permesso (prompt se risolve anche in LAN fisica).
      expect(
        localNetworkResolutionHost(
          'http://nas.casa:8080',
          allowHttpOutsideLocalAllowlist: true,
        ),
        'nas.casa',
      );
      expect(
        localNetworkResolutionHost(
          'http://notes.example.com',
          allowHttpOutsideLocalAllowlist: true,
        ),
        'notes.example.com',
      );
      expect(
        localNetworkResolutionHost(
          'http://nas',
          allowHttpOutsideLocalAllowlist: true,
        ),
        'nas',
      );
      // Mai risoluzione per IP, locali classificati o ambigui http:
      // gli ambigui restano rifiutati da cleanServerUrl.
      for (final url in [
        'http://8.8.8.8:8080',
        'http://192.168.1.10:8080',
        'http://nas.local',
        'http://macchina.ts.net',
        'http://localhost:8080',
        'http://3232235521',
        'http://192.168.001.1',
        'http://nas.123',
      ]) {
        expect(
          localNetworkResolutionHost(url, allowHttpOutsideLocalAllowlist: true),
          isNull,
          reason: url,
        );
      }
      expect(localNetworkResolutionHost('ftp://nas.casa'), isNull);
      expect(localNetworkResolutionHost(''), isNull);
      expect(localNetworkResolutionHost('non un url'), isNull);
      expect(localNetworkResolutionHost('https://./'), isNull);
    });
  });

  group('isLocalNetworkResolvedAddress (indirizzi risolti via DNS)', () {
    bool resolved(String address) =>
        isLocalNetworkResolvedAddress(InternetAddress(address).rawAddress);

    test('IPv4 privato/link-local: confini di ogni range', () {
      for (final address in [
        '10.0.0.0',
        '10.255.255.255',
        '172.16.0.0',
        '172.31.255.255',
        '192.168.0.0',
        '192.168.255.255',
        '169.254.0.0',
        '169.254.255.255',
      ]) {
        expect(resolved(address), isTrue, reason: address);
      }
      for (final address in [
        '9.255.255.255',
        '11.0.0.0',
        '172.15.255.255',
        '172.32.0.0',
        '192.167.255.255',
        '192.169.0.0',
        '169.253.255.255',
        '169.255.0.0',
      ]) {
        expect(resolved(address), isFalse, reason: address);
      }
    });

    test('IPv4 non locale: CGNAT, loopback, pubblico, riservati', () {
      for (final address in [
        '100.64.0.0', // CGNAT: rotta VPN, non gated
        '100.127.255.255',
        '100.63.255.255',
        '100.128.0.0',
        '127.0.0.1', // loopback: tutto 127/8 fuori
        '127.255.255.254',
        '0.0.0.0',
        '8.8.8.8',
        '192.0.2.1', // documentazione
        '198.18.0.1', // benchmarking
        '224.0.0.1', // multicast
        '240.0.0.1', // riservato
        '255.255.255.255',
      ]) {
        expect(resolved(address), isFalse, reason: address);
      }
    });

    test('IPv6 ULA/link-local dentro, resto fuori', () {
      for (final address in [
        'fc00::',
        'fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
        'fd00::1',
        'fe80::1',
        'febf:ffff::1',
      ]) {
        expect(resolved(address), isTrue, reason: address);
      }
      for (final address in [
        'fbff::1', // appena sotto fc00::/7
        'fe00::1', // tra ULA e link-local
        'fe7f::1', // appena sotto fe80::/10
        'fec0::1', // site-local deprecato
        'ff02::1', // multicast
        '::', // non specificato
        '::1', // loopback
        '2001:db8::1', // globale/documentazione
        '2606:4700:4700::1111', // globale
        '64:ff9b::192.168.0.1', // NAT64: non locale anche se incorpora LAN
        '::192.168.0.1', // IPv4-compatible deprecato
      ]) {
        expect(resolved(address), isFalse, reason: address);
      }
    });

    test('IPv4-mapped: ricondotto alla regola IPv4', () {
      for (final address in [
        '::ffff:192.168.0.1',
        '::ffff:10.0.0.1',
        '::ffff:172.31.255.255',
        '::ffff:169.254.1.1',
      ]) {
        expect(resolved(address), isTrue, reason: address);
      }
      for (final address in [
        '::ffff:8.8.8.8',
        '::ffff:100.64.0.1', // CGNAT anche da mapped
        '::ffff:127.0.0.1',
        '::ffff:172.32.0.1',
      ]) {
        expect(resolved(address), isFalse, reason: address);
      }
    });

    test('lunghezze errate e byte fuori range: non locale', () {
      expect(isLocalNetworkResolvedAddress(const []), isFalse);
      expect(isLocalNetworkResolvedAddress(const [10, 0, 0]), isFalse);
      expect(isLocalNetworkResolvedAddress(const [10, 0, 0, 1, 0]), isFalse);
      expect(
        isLocalNetworkResolvedAddress(List.filled(15, 0)..[0] = 0xfd),
        isFalse,
      );
      expect(
        isLocalNetworkResolvedAddress(List.filled(17, 0)..[0] = 0xfd),
        isFalse,
      );
      expect(isLocalNetworkResolvedAddress(const [10, 0, 0, 256]), isFalse);
      expect(isLocalNetworkResolvedAddress(const [10, -1, 0, 1]), isFalse);
    });
  });
}
