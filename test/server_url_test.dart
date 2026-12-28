import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/utils/server_url.dart';

void main() {
  test('normalizza le slash finali e accetta https', () {
    expect(
      cleanServerUrl(' https://notes.example.com/// '),
      'https://notes.example.com',
    );
  });

  test('http è ammesso solo verso il loopback', () {
    expect(cleanServerUrl('http://localhost:8080'), 'http://localhost:8080');
    expect(cleanServerUrl('http://127.0.0.1:8080'), 'http://127.0.0.1:8080');
    expect(cleanServerUrl('http://[::1]:8080'), 'http://[::1]:8080');
    expect(
      () => cleanServerUrl('http://notes.example.com'),
      throwsA(
        isA<ServerUrlException>().having(
          (e) => e.problem,
          'problem',
          ServerUrlProblem.insecure,
        ),
      ),
    );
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
}
