import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';
import 'package:scripta/features/sync/models/sync_models.dart';

class _CloseTrackingClient extends http.BaseClient {
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    return http.StreamedResponse(const Stream<List<int>>.empty(), 200);
  }

  @override
  void close() {
    closed = true;
    super.close();
  }
}

void main() {
  group('SyncApiService Unit Tests', () {
    test('close does not close an injected client owned by the caller', () {
      final client = _CloseTrackingClient();
      final service = SyncApiService(client);

      service.close();

      expect(client.closed, isFalse);
      client.close();
      expect(client.closed, isTrue);
    });

    test('checkHealth returns true on 200 and false on error', () async {
      final client = MockClient((request) async {
        if (request.url.path == '/healthz') {
          return http.Response('ok', 200);
        }
        return http.Response('not found', 404);
      });

      final service = SyncApiService(client);
      final isOnline = await service.checkHealth('http://localhost:8080');
      expect(isOnline, isTrue);

      final isOffline = await service.checkHealth(
        'http://localhost:8080/nonexistent',
      );
      expect(isOffline, isFalse);
    });

    test('login succeeds and parses LoginResponseDto', () async {
      final client = MockClient((request) async {
        if (request.url.path == '/api/v1/auth/login') {
          final body = json.decode(request.body) as Map<String, dynamic>;
          if (body['username'] == 'mario.rossi' &&
              body['password'] == 'segreta') {
            return http.Response(
              json.encode({
                'token': 'mock.jwt.token',
                'expires_at': 1767225600,
                'user_id': 'u1',
                'username': 'mario.rossi',
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            json.encode({'error': 'credenziali non valide'}),
            401,
          );
        }
        return http.Response('error', 500);
      });

      final service = SyncApiService(client);
      final resp = await service.login(
        baseUrl: 'http://localhost:8080',
        username: 'mario.rossi',
        password: 'segreta',
      );

      expect(resp.token, 'mock.jwt.token');
      expect(resp.username, 'mario.rossi');

      expect(
        () => service.login(
          baseUrl: 'http://localhost:8080',
          username: 'wrong',
          password: 'pwd',
        ),
        throwsA(isA<SyncApiException>()),
      );
    });

    test(
      'logout uses the shared headers and conditional refresh body',
      () async {
        final requests = <http.Request>[];
        final client = MockClient((request) async {
          requests.add(request);
          return http.Response('', 200);
        });
        final service = SyncApiService(client);

        await service.logout(
          baseUrl: 'http://localhost:8080',
          token: 'token123',
          refreshToken: 'refresh-1',
        );
        await service.logout(
          baseUrl: 'http://localhost:8080',
          token: 'token123',
        );

        expect(requests, hasLength(2));
        for (final request in requests) {
          expect(request.headers['authorization'], 'Bearer token123');
          expect(
            request.headers['x-scripta-client'],
            SyncApiService.clientHeaderValue,
          );
        }
        expect(requests[0].headers['content-type'], 'application/json');
        expect(json.decode(requests[0].body), {'refresh_token': 'refresh-1'});
        expect(requests[1].headers.containsKey('content-type'), isFalse);
        expect(requests[1].body, isEmpty);
      },
    );

    test('getUserSettings and updateUserSettings work properly', () async {
      final client = MockClient((request) async {
        if (request.url.path == '/api/v1/user/settings') {
          if (request.headers['authorization'] != 'Bearer token123') {
            return http.Response('unauthorized', 401);
          }
          if (request.method == 'GET') {
            return http.Response(
              json.encode({
                'theme': 'dark',
                'color_scheme': 'oled',
                'language': 'it',
                'font_family': 'Inter',
                'font_size': 16,
                'line_spacing': 1.6,
                'layout': 'split',
                'updated_at': 1756950000000,
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          } else if (request.method == 'PUT') {
            final body = json.decode(request.body) as Map<String, dynamic>;
            body['updated_at'] = 1756960000000;
            return http.Response(
              json.encode(body),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
        }
        return http.Response('not found', 404);
      });

      final service = SyncApiService(client);

      final settings = await service.getUserSettings(
        baseUrl: 'http://localhost:8080',
        token: 'token123',
      );
      expect(settings.theme, 'dark');
      expect(settings.colorScheme, 'oled');

      final updated = await service.updateUserSettings(
        baseUrl: 'http://localhost:8080',
        token: 'token123',
        settings: const UserSettingsDto(
          theme: 'light',
          colorScheme: 'clean_light',
          language: 'en',
          fontFamily: 'Roboto',
          fontSize: 18,
          lineSpacing: 1.5,
        ),
      );
      expect(updated.theme, 'light');
      expect(updated.colorScheme, 'clean_light');
      expect(updated.fontSize, 18);
    });

    test(
      'sync sends last_synced_at + folders/notes and parses the pull response',
      () async {
        final client = MockClient((request) async {
          if (request.url.path == '/api/v1/sync') {
            final body = json.decode(request.body) as Map<String, dynamic>;
            expect(body['last_synced_at'], 1000);
            final notes = body['notes'] as List<dynamic>;
            expect(notes.first['id'], 'note-1');
            expect(notes.first['folder_id'], 'folder-1');

            return http.Response(
              json.encode({
                'server_time': 2000,
                'folders': [
                  {
                    'id': 'folder-remote',
                    'name': 'Dal server',
                    'parent_id': null,
                    'updated_at': 1500,
                    'deleted_at': null,
                  },
                ],
                'notes': [
                  {
                    'id': 'note-conflict',
                    'title': 'Versione server più recente',
                    'content': '# Vince il server',
                    'folder_id': null,
                    'updated_at': 1800,
                    'deleted_at': null,
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('error', 500);
        });

        final service = SyncApiService(client);
        final syncResp = await service.sync(
          baseUrl: 'http://localhost:8080',
          token: 'valid_token',
          lastSyncedAt: 1000,
          folders: const [],
          notes: const [
            NoteChangeDto(
              id: 'note-1',
              title: 'Mia nota',
              content: '# Mia nota',
              folderId: 'folder-1',
              isFavorite: false,
              isPinned: false,
              orderIndex: 0,
              createdAt: 1200,
              updatedAt: 1200,
              deletedAt: null,
            ),
          ],
        );

        expect(syncResp.serverTime, 2000);
        expect(syncResp.folders.length, 1);
        expect(syncResp.folders.first.name, 'Dal server');
        expect(syncResp.notes.length, 1);
        expect(syncResp.notes.first.content, '# Vince il server');
      },
    );

    test(
      'un 200 con JSON malformato è un 502 non transitorio, non offline',
      () async {
        final client = MockClient(
          (_) async => http.Response('<html>non json</html>', 200),
        );
        final service = SyncApiService(client);

        expect(
          () => service.sync(
            baseUrl: 'http://localhost:8080',
            token: 't',
            lastSyncedAt: 0,
            folders: const [],
            notes: const [],
          ),
          throwsA(
            predicate(
              (e) =>
                  e is SyncApiException &&
                  e.statusCode == 502 &&
                  e.message.contains('non valida'),
            ),
          ),
        );
      },
    );

    test('un 200 senza server_time valido è un 502', () async {
      final client = MockClient(
        (_) async => http.Response(
          json.encode({
            'full_resync': false,
            'folders': <Object>[],
            'notes': <Object>[],
          }),
          200,
          headers: {'content-type': 'application/json'},
        ),
      );
      final service = SyncApiService(client);

      expect(
        () => service.sync(
          baseUrl: 'http://localhost:8080',
          token: 't',
          lastSyncedAt: 1000,
          folders: const [],
          notes: const [],
        ),
        throwsA(predicate((e) => e is SyncApiException && e.statusCode == 502)),
      );
    });

    test(
      '403 account_blocked conserva il codice stabile sulle impostazioni',
      () async {
        final client = MockClient(
          (_) async => http.Response(
            json.encode({
              'error': 'account bloccato',
              'code': 'account_blocked',
            }),
            403,
          ),
        );

        final service = SyncApiService(client);

        expect(
          () => service.getUserSettings(
            baseUrl: 'http://localhost:8080',
            token: 't',
          ),
          throwsA(
            predicate(
              (e) =>
                  e is SyncApiException &&
                  e.statusCode == 403 &&
                  e.code == 'account_blocked',
            ),
          ),
        );

        expect(
          () => service.updateUserSettings(
            baseUrl: 'http://localhost:8080',
            token: 't',
            settings: const UserSettingsDto(),
          ),
          throwsA(
            predicate(
              (e) =>
                  e is SyncApiException &&
                  e.statusCode == 403 &&
                  e.code == 'account_blocked',
            ),
          ),
        );
      },
    );

    test('handles 401 token expiration across all endpoints', () async {
      final client = MockClient((request) async {
        return http.Response(json.encode({'error': 'token scaduto'}), 401);
      });

      final service = SyncApiService(client);

      expect(
        () => service.getUserSettings(
          baseUrl: 'http://localhost:8080',
          token: 'expired',
        ),
        throwsA(predicate((e) => e is SyncApiException && e.statusCode == 401)),
      );

      expect(
        () => service.updateUserSettings(
          baseUrl: 'http://localhost:8080',
          token: 'expired',
          settings: const UserSettingsDto(),
        ),
        throwsA(predicate((e) => e is SyncApiException && e.statusCode == 401)),
      );

      expect(
        () => service.sync(
          baseUrl: 'http://localhost:8080',
          token: 'expired',
          lastSyncedAt: 0,
          folders: const [],
          notes: const [],
        ),
        throwsA(predicate((e) => e is SyncApiException && e.statusCode == 401)),
      );
    });

    test(
      'handles 503 (server busy) as a SyncApiException with statusCode 503',
      () async {
        final client = MockClient((request) async {
          return http.Response(
            json.encode({
              'error': 'database temporaneamente occupato, riprovare',
            }),
            503,
          );
        });

        final service = SyncApiService(client);

        expect(
          () => service.sync(
            baseUrl: 'http://localhost:8080',
            token: 't',
            lastSyncedAt: 0,
            folders: const [],
            notes: const [],
          ),
          throwsA(
            predicate((e) => e is SyncApiException && e.statusCode == 503),
          ),
        );
      },
    );

    test('rifiuta http in chiaro verso host non loopback', () async {
      final service = SyncApiService(
        MockClient((request) async {
          fail('nessuna richiesta deve partire verso http non loopback');
        }),
      );

      expect(
        () => service.login(
          baseUrl: 'http://example.com',
          username: 'u',
          password: 'p',
        ),
        throwsA(isA<SyncApiException>()),
      );
      expect(await service.checkHealth('http://example.com'), isFalse);
    });

    test(
      'rifiuta credenziali, query e frammenti nell\'URL del server',
      () async {
        final service = SyncApiService(
          MockClient((request) async {
            fail('nessuna richiesta deve partire con un URL non valido');
          }),
        );

        for (final url in [
          'https://user:password@example.com',
          'https://example.com?token=segreto',
          'https://example.com#frammento',
        ]) {
          await expectLater(
            service.login(baseUrl: url, username: 'u', password: 'p'),
            throwsA(
              predicate((e) => e is SyncApiException && e.statusCode == 400),
            ),
          );
        }
        expect(
          await service.checkHealth('https://user:password@example.com'),
          isFalse,
        );
      },
    );
  });
}
