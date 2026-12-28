import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:scripta/core/utils/http_guard.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';

const String _base = 'https://notes.example.com';

http.StreamedResponse _streamed(
  int status,
  List<List<int>> chunks, {
  Map<String, String> headers = const {},
}) {
  return http.StreamedResponse(
    Stream.fromIterable(chunks),
    status,
    headers: headers,
  );
}

void main() {
  group('SEC-01 redirect mai seguiti (sync)', () {
    for (final status in [301, 302, 303, 307]) {
      for (final location in [
        'https://attacker.example/collect', // cross-origin
        'https://evil.notes.example.com/collect', // sottodominio
        'http://notes.example.com/collect', // downgrade same-host
      ]) {
        test(
          'login $status -> $location: errore, nessuna seconda richiesta',
          () async {
            final requests = <http.BaseRequest>[];
            final service = SyncApiService(
              MockClient.streaming((request, _) async {
                requests.add(request);
                return _streamed(
                  status,
                  const [],
                  headers: {'location': location},
                );
              }),
            );
            await expectLater(
              service.login(baseUrl: _base, username: 'u', password: 'p'),
              throwsA(
                isA<SyncApiException>()
                    .having((e) => e.statusCode, 'status', status)
                    .having((e) => e.code, 'code', 'redirect_refused')
                    .having((e) => e.message, 'message', contains('redirect')),
              ),
            );
            expect(requests, hasLength(1));
            expect(requests.single.followRedirects, isFalse);
            expect(requests.single.maxRedirects, 0);
          },
        );
      }
    }

    test('settings GET e sync POST rifiutano il redirect', () async {
      var count = 0;
      final service = SyncApiService(
        MockClient.streaming((request, _) async {
          count++;
          expect(request.followRedirects, isFalse);
          return _streamed(
            302,
            const [],
            headers: {'location': 'https://evil.notes.example.com/'},
          );
        }),
      );
      await expectLater(
        service.getUserSettings(baseUrl: _base, token: 'tok'),
        throwsA(
          isA<SyncApiException>().having(
            (e) => e.code,
            'code',
            'redirect_refused',
          ),
        ),
      );
      await expectLater(
        service.sync(
          baseUrl: _base,
          token: 'tok',
          lastSyncedAt: 0,
          folders: const [],
          notes: const [],
        ),
        throwsA(
          isA<SyncApiException>().having(
            (e) => e.code,
            'code',
            'redirect_refused',
          ),
        ),
      );
      expect(count, 2);
    });

    test(
      'health/logout/logout-all: redirect = non riuscito, una richiesta',
      () async {
        var count = 0;
        final service = SyncApiService(
          MockClient.streaming((request, _) async {
            count++;
            return _streamed(
              307,
              const [],
              headers: {'location': 'http://notes.example.com/'},
            );
          }),
        );
        expect(await service.checkHealth(_base), isFalse);
        await service.logout(baseUrl: _base, token: 'tok'); // best effort
        expect(await service.logoutAll(baseUrl: _base, token: 'tok'), isFalse);
        expect(count, 3);
      },
    );

    test(
      'server locale reale: la destinazione del redirect non riceve nulla',
      () async {
        HttpOverrides.global = null; // niente HttpClient finto di flutter_test
        var targetHits = 0;
        final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final targetSub = target.listen((request) async {
          targetHits++;
          request.response.statusCode = 200;
          await request.response.close();
        });
        var sourceHits = 0;
        String? seenAuth;
        final source = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final sourceSub = source.listen((request) async {
          sourceHits++;
          seenAuth = request.headers.value('authorization');
          await request.drain<void>();
          request.response.statusCode = 302;
          request.response.headers.set(
            'location',
            'http://127.0.0.1:${target.port}/collect',
          );
          await request.response.close();
        });
        final service = SyncApiService();
        try {
          await expectLater(
            service.getUserSettings(
              baseUrl: 'http://127.0.0.1:${source.port}',
              token: 'segreto',
            ),
            throwsA(
              isA<SyncApiException>().having(
                (e) => e.code,
                'code',
                'redirect_refused',
              ),
            ),
          );
          // Lascia il tempo a un'eventuale seconda richiesta di partire.
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(sourceHits, 1);
          expect(seenAuth, 'Bearer segreto');
          expect(targetHits, 0);
        } finally {
          service.close();
          await sourceSub.cancel();
          await targetSub.cancel();
          await source.close(force: true);
          await target.close(force: true);
        }
      },
    );
  });

  group('SEC-02 tetti sui corpi fuori sync', () {
    test('health: corpo enorme non accumulato, lettura annullata', () async {
      var cancelled = false;
      final controller = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      controller.add(List<int>.filled(1024 * 1024, 65));
      final service = SyncApiService(
        MockClient.streaming(
          (_, _) async => http.StreamedResponse(controller.stream, 200),
        ),
      );
      expect(await service.checkHealth(_base), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(cancelled, isTrue);
      await controller.close();
    });

    test('login 200 oltre 256 KiB: 502 e lettura annullata', () async {
      var cancelled = false;
      final controller = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      controller.add(List<int>.filled(300 * 1024, 65));
      final service = SyncApiService(
        MockClient.streaming(
          (_, _) async => http.StreamedResponse(controller.stream, 200),
        ),
      );
      await expectLater(
        service.login(baseUrl: _base, username: 'u', password: 'p'),
        throwsA(
          isA<SyncApiException>()
              .having((e) => e.statusCode, 'status', 502)
              .having((e) => e.code, 'code', 'response_too_large'),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(cancelled, isTrue);
      await controller.close();
    });

    test('settings 200 oltre il tetto: 502', () async {
      final service = SyncApiService(
        MockClient.streaming(
          (_, _) async => _streamed(200, [List<int>.filled(300 * 1024, 65)]),
        ),
      );
      await expectLater(
        service.getUserSettings(baseUrl: _base, token: 't'),
        throwsA(
          isA<SyncApiException>().having(
            (e) => e.code,
            'code',
            'response_too_large',
          ),
        ),
      );
    });

    test(
      'corpo d\'errore enorme: troncato, status e codice preservati',
      () async {
        final body = utf8.encode(
          '${jsonEncode({'error': 'bloccato', 'code': 'account_blocked'})}'
          '${' ' * (200 * 1024)}',
        );
        final service = SyncApiService(
          MockClient.streaming((_, _) async => _streamed(403, [body])),
        );
        await expectLater(
          service.getUserSettings(baseUrl: _base, token: 't'),
          throwsA(
            isA<SyncApiException>()
                .having((e) => e.statusCode, 'status', 403)
                .having((e) => e.code, 'code', 'account_blocked'),
          ),
        );
      },
    );

    test('guardedSend: la scadenza annulla l\'accumulo del corpo', () async {
      var cancelled = false;
      final controller = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      controller.add(utf8.encode('{"parziale":'));
      final client = MockClient.streaming(
        (_, _) async => http.StreamedResponse(controller.stream, 200),
      );
      await expectLater(
        guardedSend(
          client,
          http.Request('GET', Uri.parse('$_base/healthz')),
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(isA<TimeoutException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(cancelled, isTrue);
      await controller.close();
    });

    test('comportamento normale invariato: login 200 piccolo', () async {
      final service = SyncApiService(
        MockClient((request) async {
          expect(request.followRedirects, isFalse);
          return http.Response(
            jsonEncode({
              'token': 'tok',
              'refresh_token': 'ref',
              'expires_at': 1767225600,
              'user_id': 'u1',
              'username': 'mario',
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      final dto = await service.login(
        baseUrl: _base,
        username: 'mario',
        password: 'segreta',
      );
      expect(dto.token, 'tok');
    });
  });

  group('R-04 guardedByteStream: backpressure', () {
    test('pausa del consumatore mette in pausa la sorgente', () async {
      var sourcePaused = false;
      var sourceResumed = false;
      final source = StreamController<List<int>>(
        onPause: () => sourcePaused = true,
        onResume: () => sourceResumed = true,
      );
      final received = <int>[];
      final subscription = guardedByteStream(
        source.stream,
        maxBytes: 1024,
        idleTimeout: const Duration(seconds: 5),
        totalTimeout: const Duration(seconds: 5),
      ).listen(received.addAll);
      source.add([1]);
      await Future<void>.delayed(Duration.zero);
      expect(received, [1]);

      subscription.pause();
      await Future<void>.delayed(Duration.zero);
      expect(sourcePaused, isTrue);

      subscription.resume();
      await Future<void>.delayed(Duration.zero);
      expect(sourceResumed, isTrue);
      source.add([2]);
      await Future<void>.delayed(Duration.zero);
      expect(received, [1, 2]);

      await subscription.cancel();
      await source.close();
    });

    test('idle non scatta mentre il consumatore è in pausa', () async {
      final source = StreamController<List<int>>();
      final received = <int>[];
      Object? error;
      final subscription = guardedByteStream(
        source.stream,
        maxBytes: 1024,
        idleTimeout: const Duration(milliseconds: 60),
        totalTimeout: const Duration(seconds: 5),
      ).listen(received.addAll, onError: (Object e) => error = e);
      source.add([1]);
      await Future<void>.delayed(Duration.zero);
      subscription.pause();
      // Oltre il timeout di inattività: la pausa è del consumatore
      // (es. scrittura su disco), non silenzio della rete.
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(error, isNull);
      subscription.resume();
      source.add([2]);
      await Future<void>.delayed(Duration.zero);
      expect(received, [1, 2]);
      expect(error, isNull);
      await subscription.cancel();
      await source.close();
    });
  });

  group('R-08 watchdog sync prima degli header', () {
    test('risposta tardiva: corpo annullato, niente accumulo', () async {
      var cancelled = false;
      final controller = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      controller.add(utf8.encode('{"notes":[]}'));
      final service = SyncApiService(
        MockClient.streaming((_, _) async {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          return http.StreamedResponse(controller.stream, 200);
        }),
        const SyncTimeouts(
          connect: Duration(milliseconds: 50),
          idle: Duration(milliseconds: 50),
          serverWait: Duration(milliseconds: 50),
          total: Duration(seconds: 5),
        ),
      );
      await expectLater(
        service.sync(
          baseUrl: _base,
          token: 'tok',
          lastSyncedAt: 0,
          folders: const [],
          notes: const [],
        ),
        throwsA(isA<TimeoutException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(cancelled, isTrue);
      await controller.close();
    });

    test('304 non è un redirect rifiutato (R-14)', () async {
      final client = MockClient.streaming(
        (_, _) async => _streamed(304, const []),
      );
      final response = await guardedSend(
        client,
        http.Request('GET', Uri.parse('$_base/healthz')),
        timeout: const Duration(seconds: 5),
      );
      expect(response.statusCode, 304);
    });
  });

  group('SEC-13 messaggio server sanificato', () {
    test('controlli/bidi rimossi e lunghezza limitata', () async {
      final evil = 'errore\u202e maligno\n${'x' * 1000}';
      final service = SyncApiService(
        MockClient(
          // Byte UTF-8 espliciti: http.Response(String) senza charset
          // codifica in latin-1 e U+202E non è rappresentabile, quindi il
          // mock lancerebbe prima ancora di raggiungere il servizio.
          (_) async => http.Response.bytes(
            utf8.encode(jsonEncode({'error': evil, 'code': 'Bad Code!'})),
            500,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      try {
        await service.login(baseUrl: _base, username: 'u', password: 'p');
        fail('doveva lanciare');
      } on SyncApiException catch (e) {
        expect(e.message.contains('\u202e'), isFalse);
        expect(e.message.contains('\n'), isFalse);
        expect(e.message.length, lessThanOrEqualTo(301));
        expect(e.code, isNull);
      }
    });
  });
}
