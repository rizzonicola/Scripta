import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/utils/server_url.dart';

void main() {
  test('normalizza le slash finali e accetta https', () {
    expect(cleanServerUrl(' https://notes.example.com/// '), 'https://notes.example.com');
  });

  test('http è ammesso solo verso il loopback', () {
    expect(cleanServerUrl('http://localhost:8080'), 'http://localhost:8080');
    expect(cleanServerUrl('http://127.0.0.1:8080'), 'http://127.0.0.1:8080');
    expect(cleanServerUrl('http://[::1]:8080'), 'http://[::1]:8080');
    expect(
      () => cleanServerUrl('http://notes.example.com'),
      throwsA(isA<ServerUrlException>().having((e) => e.problem, 'problem', ServerUrlProblem.insecure)),
    );
  });

  test('rifiuta schemi e componenti non validi', () {
    expect(
      () => cleanServerUrl('ftp://notes.example.com'),
      throwsA(isA<ServerUrlException>().having((e) => e.problem, 'problem', ServerUrlProblem.scheme)),
    );
    expect(
      () => cleanServerUrl('https://user:pass@notes.example.com'),
      throwsA(isA<ServerUrlException>().having((e) => e.problem, 'problem', ServerUrlProblem.components)),
    );
    expect(
      () => cleanServerUrl('https://notes.example.com?token=x'),
      throwsA(isA<ServerUrlException>().having((e) => e.problem, 'problem', ServerUrlProblem.components)),
    );
  });
}
