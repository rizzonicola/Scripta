// Core dello switch di restrizione http alla rete locale: default
// attivo (http solo loopback/allowlist locale), spento ammette http
// anche pubblico senza controllo di privatezza. Forma URL, gate
// (resolver fake, mai rete reale), client, persistenza e sessione
// attiva. UI/dialog/l10n dello switch hanno i loro widget test
// separati.

import 'dart:async' show Completer, unawaited;
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/services/local_network_permission_service.dart';
import 'package:scripta/core/services/secure_storage_provider.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:scripta/core/utils/server_url.dart';
import 'package:scripta/features/attachments/providers/attachment_services_provider.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/attachments/services/blob_api_service.dart';
import 'package:scripta/features/sync/models/sync_config.dart';
import 'package:scripta/features/sync/providers/sync_provider.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';
import 'package:scripta/features/sync/models/sync_models.dart'
    show NoteChangeDto, UserSettingsDto;
import 'package:scripta/features/sync/providers/sync_settings_gateway.dart'
    show SyncSettingsPushOutcome;
import 'package:scripta/features/sync/webdav/webdav_client.dart';
import 'package:scripta/features/sync/webdav/webdav_connect.dart'
    show resolveWebDavTarget;
import 'package:scripta/features/sync/webdav/webdav_errors.dart'
    show WebDavErrorKind, WebDavException;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_webdav_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('cleanServerUrl / isHttpOutsideLocalAllowlist', () {
    test('restrizione attiva (default): fuori allowlist rifiutato', () {
      for (final url in [
        'http://nas.casa:8080',
        'http://notes.example.com',
        'http://8.8.8.8:8080',
        'http://[2001:db8::1]:8080',
      ]) {
        expect(
          () => cleanServerUrl(url),
          throwsA(
            isA<ServerUrlException>().having(
              (e) => e.problem,
              'problem',
              ServerUrlProblem.insecure,
            ),
          ),
          reason: url,
        );
        expect(isHttpOutsideLocalAllowlist(url), isTrue, reason: url);
      }
    });

    test('opt-in: nome e IP pubblico ammessi in forma, normalizzati', () {
      expect(
        cleanServerUrl(
          'http://NAS.Casa.:8080/',
          allowHttpOutsideLocalAllowlist: true,
        ),
        'http://nas.casa:8080',
      );
      expect(
        cleanServerUrl(
          'http://notes.example.com',
          allowHttpOutsideLocalAllowlist: true,
        ),
        'http://notes.example.com',
      );
      expect(
        cleanServerUrl(
          'http://8.8.8.8:8080',
          allowHttpOutsideLocalAllowlist: true,
        ),
        'http://8.8.8.8:8080',
      );
      expect(
        cleanServerUrl(
          'http://[2001:db8::1]:8080',
          allowHttpOutsideLocalAllowlist: true,
        ),
        'http://[2001:db8::1]:8080',
      );
      expect(
        cleanServerUrl('http://nas:8080', allowHttpOutsideLocalAllowlist: true),
        'http://nas:8080',
      );
      expect(
        cleanServerUrl(
          'http://nas_casa:8080',
          allowHttpOutsideLocalAllowlist: true,
        ),
        'http://nas_casa:8080',
      );
    });

    test('opt-in non apre mai forme ambigue o componenti invalide', () {
      for (final url in [
        'http://3232235521:8080',
        'http://0x7f000001:8080',
        'http://192.168.001.1:8080',
        'http://192.168.1:8080',
        'http://0177.0.0.1:8080',
        'http://nas.123:8080',
        'http://999.999.999.999:8080',
        'http://[2001:db8::1%eth0]:8080',
        'http://user:pass@notes.example.com',
        'http://notes.example.com?x=1',
        'http://notes.example.com#frag',
        'http://notes.example.com:99999',
      ]) {
        expect(
          () => cleanServerUrl(url, allowHttpOutsideLocalAllowlist: true),
          throwsA(isA<ServerUrlException>()),
          reason: url,
        );
        expect(isValidHttpOutsideLocalAllowlistUrl(url), isFalse, reason: url);
      }
    });

    test('userinfo vuota rifiutata sempre; @ nel path lecito', () {
      for (final url in [
        'http://@notes.example.com',
        'https://@notes.example.com',
        'http://@192.168.1.10:8080',
        'http://@127.0.0.1:8080',
      ]) {
        for (final allow in [false, true]) {
          expect(
            () => cleanServerUrl(url, allowHttpOutsideLocalAllowlist: allow),
            throwsA(
              isA<ServerUrlException>().having(
                (e) => e.problem,
                'problem',
                ServerUrlProblem.components,
              ),
            ),
            reason: '$url allow=$allow',
          );
        }
      }
      expect(
        cleanServerUrl('https://notes.example.com/@mario'),
        'https://notes.example.com/@mario',
      );
    });

    test('forma host ambigua: classificazione per la UI', () {
      for (final url in [
        'http://3232235521:8080',
        'http://192.168.001.1:8080',
        'http://192.168.1:8080',
        'http://0x7f000001:8080',
      ]) {
        expect(isHttpAmbiguousHostForm(url), isTrue, reason: url);
      }
      for (final url in [
        'http://notes.example.com',
        'http://8.8.8.8:8080',
        'http://192.168.1.10:8080',
        'http://nas.local:8080',
        'https://3232235521:8080',
        'http://127.0.0.1:8080',
      ]) {
        expect(isHttpAmbiguousHostForm(url), isFalse, reason: url);
      }
    });

    test('avviso non cifrato: fuori allowlist solo con opt-in', () {
      for (final url in [
        'http://nas.casa',
        'http://notes.example.com',
        'http://8.8.8.8',
        'http://[2001:db8::1]',
      ]) {
        expect(isUnencryptedHttpServerUrl(url), isFalse, reason: url);
        expect(
          isUnencryptedHttpServerUrl(url, allowHttpOutsideLocalAllowlist: true),
          isTrue,
          reason: url,
        );
      }
      expect(
        isUnencryptedHttpServerUrl(
          'http://127.0.0.1',
          allowHttpOutsideLocalAllowlist: true,
        ),
        isFalse,
        reason: 'loopback: mai avviso',
      );
    });
  });

  group('gate LocalNetworkPermissionService', () {
    const channel = MethodChannel('io.github.scripta/local_network');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    final resolved = <String>[];
    var checkGranted = true;
    var requestGranted = true;

    LocalNetworkPermissionService service({
      bool isAndroid = true,
      List<String> addresses = const ['192.168.1.10'],
      Object? resolverError,
      Duration resolutionTimeout = const Duration(seconds: 3),
      Duration resolverDelay = Duration.zero,
    }) => LocalNetworkPermissionService(
      channel: channel,
      isAndroid: isAndroid,
      resolutionTimeout: resolutionTimeout,
      resolver: (host) async {
        resolved.add(host);
        if (resolverDelay > Duration.zero) {
          await Future<void>.delayed(resolverDelay);
        }
        if (resolverError != null) throw resolverError;
        return [for (final a in addresses) InternetAddress(a)];
      },
    );

    setUp(() {
      calls.clear();
      resolved.clear();
      checkGranted = true;
      requestGranted = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return call.method == 'checkPermission' ? checkGranted : requestGranted;
      });
    });
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('restrizione attiva: rifiuto senza DNS né canale, ogni '
        'piattaforma', () async {
      for (final url in [
        'http://nas.casa',
        'http://notes.example.com',
        'http://8.8.8.8:8080',
      ]) {
        for (final isAndroid in [true, false]) {
          expect(
            await service(isAndroid: isAndroid)
                .ensureForUrl(url, interactive: true),
            LocalNetworkPermissionResult.httpBlockedBySetting,
            reason: '$url android=$isAndroid',
          );
        }
      }
      expect(resolved, isEmpty);
      expect(calls, isEmpty);
    });

    test('restrizione spenta, nome pubblico: procede, nessun prompt', () async {
      checkGranted = false;
      expect(
        await service(addresses: ['8.8.8.8']).ensureForUrl(
          'http://notes.example.com',
          interactive: true,
          restrictHttpToLocalNetwork: false,
        ),
        LocalNetworkPermissionResult.notNeeded,
      );
      expect(resolved, ['notes.example.com']);
      expect(calls, ['checkPermission']);
    });

    test('restrizione spenta, misto locale+pubblico e permesso '
        'negato: interattivo prompt, automatico denied', () async {
      checkGranted = false;
      requestGranted = true;
      final svc = service(addresses: ['8.8.8.8', '192.168.1.10']);
      expect(
        await svc.ensureForUrl(
          'http://nas.casa',
          interactive: true,
          restrictHttpToLocalNetwork: false,
        ),
        LocalNetworkPermissionResult.granted,
      );
      expect(calls, ['checkPermission', 'requestPermission']);
      calls.clear();
      expect(
        await svc.ensureForUrl(
          'http://nas.casa',
          interactive: false,
          restrictHttpToLocalNetwork: false,
        ),
        LocalNetworkPermissionResult.denied,
      );
      expect(calls, ['checkPermission'], reason: 'automatico: mai prompt');
    });

    test('restrizione spenta, risoluzione fallita/vuota/lenta: '
        'fail-open', () async {
      checkGranted = false;
      final cases = <LocalNetworkPermissionService>[
        service(addresses: []),
        service(resolverError: const SocketException('no dns')),
        service(
          resolutionTimeout: const Duration(milliseconds: 50),
          resolverDelay: const Duration(milliseconds: 300),
        ),
      ];
      for (final s in cases) {
        expect(
          await s.ensureForUrl(
            'http://notes.example.com',
            interactive: true,
            restrictHttpToLocalNetwork: false,
          ),
          LocalNetworkPermissionResult.notNeeded,
        );
      }
      expect(calls, everyElement('checkPermission'));
    });

    test('non-Android, restrizione spenta: procede senza DNS', () async {
      expect(
        await service(isAndroid: false, addresses: ['8.8.8.8']).ensureForUrl(
          'http://notes.example.com',
          interactive: true,
          restrictHttpToLocalNetwork: false,
        ),
        LocalNetworkPermissionResult.notNeeded,
      );
      expect(resolved, isEmpty);
      expect(calls, isEmpty);
    });
  });

  group('client backend/blob/WebDAV: callback riletto per-richiesta', () {
    test('backend pubblico con opt-in; riattivazione: rifiuto '
        'tipizzato, zero nuove richieste', () async {
      var allow = true;
      final seen = <String>[];
      final api = SyncApiService(
        MockClient((request) async {
          seen.add('${request.method} ${request.url}');
          return http.Response(
            json.encode({
              'token': 'token',
              'refresh_token': 'refresh',
              'expires_at': 4102444800,
              'user_id': 'u1',
              'username': 'mario',
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
        const SyncTimeouts(),
        () => allow,
      );
      final login = await api.login(
        baseUrl: 'http://notes.example.com',
        username: 'mario',
        password: 'password',
      );
      expect(login.token, 'token');
      expect(seen, hasLength(1));

      allow = false;
      await expectLater(
        api.login(
          baseUrl: 'http://notes.example.com',
          username: 'mario',
          password: 'password',
        ),
        throwsA(
          isA<SyncApiException>().having(
            (e) => e.code,
            'code',
            SyncApiException.httpBlockedBySettingCode,
          ),
        ),
      );
      expect(seen, hasLength(1), reason: 'nessuna richiesta dopo il flip');
      // Ambiguo anche con opt-in: URL invalido, non motivo switch.
      allow = true;
      await expectLater(
        api.login(
          baseUrl: 'http://3232235521',
          username: 'mario',
          password: 'password',
        ),
        throwsA(
          isA<SyncApiException>().having(
            (e) => e.code,
            'code',
            SyncApiException.invalidServerUrlCode,
          ),
        ),
      );
      expect(seen, hasLength(1));
    });

    test('sync payload voluminoso: riattivazione durante encode '
        'isolate ferma la richiesta prima dell\'invio', () async {
      var allow = true;
      var seen = 0;
      final api = SyncApiService(
        MockClient((request) async {
          seen++;
          return http.Response('{}', 200);
        }),
        const SyncTimeouts(),
        () => allow,
      );
      final note = NoteChangeDto(
        id: 'n1',
        title: 'grande',
        content: 'x' * (SyncApiService.isolateJsonThreshold + 1),
        folderId: null,
        isFavorite: false,
        isPinned: false,
        orderIndex: 0,
        createdAt: 0,
        updatedAt: 0,
        deletedAt: null,
      );
      // La chiamata valida l'URL e sospende sull'encode in isolate:
      // il flip sincrono qui sotto avviene in quella finestra.
      final pending = api.sync(
        baseUrl: 'http://notes.example.com',
        token: 'token',
        lastSyncedAt: 0,
        folders: const [],
        notes: [note],
      );
      allow = false;
      await expectLater(
        pending,
        throwsA(
          isA<SyncApiException>().having(
            (e) => e.code,
            'code',
            SyncApiException.httpBlockedBySettingCode,
          ),
        ),
      );
      expect(seen, 0, reason: 'nessuna richiesta dopo il flip in encode');
    });

    test('redirect Cloudflare http->https: mai seguito, una sola '
        'richiesta, credenziali non reinviate', () async {
      final seen = <http.Request>[];
      final api = SyncApiService(
        MockClient((request) async {
          seen.add(request);
          return http.Response(
            '',
            301,
            headers: {'location': 'https://notes.example.com/api/v1/sync'},
          );
        }),
        const SyncTimeouts(),
        () => true,
      );
      await expectLater(
        api.sync(
          baseUrl: 'http://notes.example.com',
          token: 'token',
          lastSyncedAt: 0,
          folders: const [],
          notes: const [],
        ),
        throwsA(isA<SyncApiException>()),
      );
      expect(seen, hasLength(1));
      expect(seen.single.followRedirects, isFalse);
      expect(seen.single.url.scheme, 'http');
    });

    test('blob pubblico con opt-in; riattivazione: codice tipizzato, '
        'zero nuove richieste', () async {
      var allow = true;
      var seen = 0;
      final blob = BlobApiService(
        MockClient((request) async {
          seen++;
          return http.Response(
            '{}',
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
        () => allow,
      );
      await blob.getConfig(baseUrl: 'http://8.8.8.8:8080', token: 'token');
      expect(seen, 1);
      allow = false;
      await expectLater(
        blob.getConfig(baseUrl: 'http://8.8.8.8:8080', token: 'token'),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            SyncApiException.httpBlockedBySettingCode,
          ),
        ),
      );
      expect(seen, 1);
    });

    const baseSegments = ['remote.php', 'dav', 'files', 'user', 'Scripta'];
    const baseUrl =
        'http://cloud.example.com/remote.php/dav/files/user/Scripta';
    final blocked = throwsA(
      isA<WebDavConnectException>().having(
        (e) => e.error,
        'error',
        WebDavConnectError.httpBlockedBySetting,
      ),
    );

    test('WebDAV pubblico: riattivazione a client costruito, nessuna '
        'nuova richiesta (PROPFIND, download, upload streaming)', () async {
      final server = FakeWebDavServer()..seedCollection(baseSegments);
      var allow = true;
      final client = WebDavClient(
        baseUrl: baseUrl,
        username: 'user',
        password: 'app-password',
        httpClient: server.client,
        allowHttpOutsideLocalAllowlist: () => allow,
      );
      await client.propfind(const [], depth: 0);
      expect(server.requests, hasLength(1));
      expect(client.isUnencryptedHttp, isTrue);

      allow = false;
      expect(
        client.isUnencryptedHttp,
        isTrue,
        reason: 'avviso sulla connessione esistente: resta',
      );
      await expectLater(client.propfind(const [], depth: 0), blocked);
      await expectLater(
        client.download(const ['attachments', 'blob.pdf'], maxBytes: 10),
        blocked,
      );
      var sourceListened = false;
      Stream<List<int>> source() async* {
        sourceListened = true;
        yield [1, 2, 3];
      }

      await expectLater(
        client.putStreamAtomically(
          const ['attachments', 'blob.pdf'],
          source(),
          contentLength: 3,
        ),
        blocked,
      );
      expect(sourceListened, isFalse, reason: 'stream nemmeno consumato');
      expect(server.requests, hasLength(1));
    });

    test(
      'WebDAV redirect Cloudflare: errore redirect, una richiesta',
      () async {
        final server = FakeWebDavServer()..seedCollection(baseSegments);
        server.intercept = (_) => http.Response(
          '',
          301,
          headers: {'location': 'https://cloud.example.com/dav'},
        );
        final client = WebDavClient(
          baseUrl: baseUrl,
          username: 'user',
          password: 'app-password',
          httpClient: server.client,
          allowHttpOutsideLocalAllowlist: () => true,
        );
        await expectLater(
          client.propfind(const [], depth: 0),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.kind,
              'kind',
              WebDavErrorKind.redirect,
            ),
          ),
        );
        expect(server.requests, hasLength(1));
      },
    );

    test('costruzione client a restrizione attiva: blocco tipizzato '
        'fatale; ambiguo resta invalidConfig', () {
      final server = FakeWebDavServer();
      expect(
        () => WebDavClient(
          baseUrl: baseUrl,
          username: 'user',
          password: 'app-password',
          httpClient: server.client,
          allowHttpOutsideLocalAllowlist: () => false,
        ),
        blocked,
      );
      expect(
        () => WebDavClient(
          baseUrl: 'http://3232235521/dav',
          username: 'user',
          password: 'app-password',
          httpClient: server.client,
          allowHttpOutsideLocalAllowlist: () => true,
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.invalidConfig,
          ),
        ),
      );
    });

    test('flip a fine probe del primo candidato: costruzione del '
        'secondo bloccata tipizzata, successo precedente scartato', () async {
      final server = FakeWebDavServer()..seedCollection(baseSegments);
      var allow = true;
      // Ultima richiesta del probe Nextcloud (PROPFIND attachments):
      // da lì il candidato è un successo, ma il flip deve impedire
      // di completare la risoluzione con quel successo.
      server.intercept = (request) {
        if (request.url.path.endsWith('/attachments/')) allow = false;
        return null;
      };
      await expectLater(
        resolveWebDavTarget(
          url: 'http://cloud.example.com',
          username: 'user',
          password: 'app-password',
          httpClientFactory: () => server.client,
          allowHttpOutsideLocalAllowlist: () => allow,
        ),
        blocked,
      );
    });

    test('riattivazione durante upload allegato WebDAV: il PUT temp '
        'in volo finisce, MOVE e cleanup non partono', () async {
      final server = FakeWebDavServer()
        ..seedCollection([...baseSegments, 'attachments']);
      var allow = true;
      server.intercept = (request) {
        if (request.method == 'PUT') allow = false;
        return null;
      };
      final client = WebDavClient(
        baseUrl: baseUrl,
        username: 'user',
        password: 'app-password',
        httpClient: server.client,
        allowHttpOutsideLocalAllowlist: () => allow,
      );
      await expectLater(
        client.putStreamAtomically(
          const ['attachments', 'blob.pdf'],
          Stream.value([1, 2, 3]),
          contentLength: 3,
        ),
        blocked,
      );
      expect(server.requests.map((r) => r.method), [
        'PUT',
      ], reason: 'solo la richiesta già in volo: niente MOVE/DELETE');
      expect(
        server.exists([...baseSegments, 'attachments', 'blob.pdf']),
        isFalse,
      );
    });
  });

  group('provider: sessione attiva, persistenza, login, WebDAV', () {
    late Directory tmp;
    late _MemoryStorage storage;
    late FakeWebDavServer webdavServer;
    final requests = <String>[];
    final resolved = <String>[];
    List<String> resolverAddresses = ['192.168.1.10'];
    var failFirstSync503 = false;
    var flipRestrictionOnFirstSync = false;
    void Function()? onResolve;
    Future<bool> Function(bool value)? restrictWriter;
    const channel = MethodChannel('io.github.scripta/local_network');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    ProviderContainer makeContainer() {
      late final ProviderContainer container;
      final service = SyncApiService(
        MockClient((request) async {
          requests.add('${request.method} ${request.url}');
          const json200 = {'content-type': 'application/json'};
          if (request.url.path == '/api/v1/sync' && failFirstSync503) {
            failFirstSync503 = false;
            if (flipRestrictionOnFirstSync) {
              flipRestrictionOnFirstSync = false;
              unawaited(
                container
                    .read(syncProvider.notifier)
                    .setRestrictHttpToLocalNetwork(true),
              );
            }
            return http.Response(
              '{"error":"busy"}',
              503,
              headers: {...json200, 'retry-after': '0'},
            );
          }
          return switch (request.url.path) {
            '/healthz' => http.Response('{}', 200, headers: json200),
            '/api/v1/auth/login' => http.Response(
              json.encode({
                'token': 'token',
                'refresh_token': 'refresh',
                'expires_at': 4102444800,
                'user_id': 'u1',
                'username': 'mario',
              }),
              200,
              headers: json200,
            ),
            '/api/v1/sync' => http.Response(
              json.encode({
                'server_time': 1000,
                'full_resync': false,
                'folders': <Object>[],
                'notes': <Object>[],
                'caps': {'attachments': true},
              }),
              200,
              headers: json200,
            ),
            _ => http.Response('{}', 200, headers: json200),
          };
        }),
        const SyncTimeouts(),
        () => !container.read(syncProvider).restrictHttpToLocalNetwork,
      );
      container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          syncApiServiceProvider.overrideWithValue(service),
          attachmentStoreProvider.overrideWithValue(
            AttachmentStore(
              rootProvider: () async => Directory(p.join(tmp.path, 'store')),
            ),
          ),
          syncProvider.overrideWith(
            (ref) => SyncNotifier(
              ref,
              service,
              storage,
              localNetworkPermission: LocalNetworkPermissionService(
                channel: channel,
                isAndroid: true,
                resolver: (host) async {
                  resolved.add(host);
                  onResolve?.call();
                  return [
                    for (final a in resolverAddresses) InternetAddress(a),
                  ];
                },
              ),
              webDavHttpClientFactory: () => webdavServer.client,
              retryWait: (_) async {},
              restrictHttpPreferenceWriter: restrictWriter,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    setUp(() async {
      requests.clear();
      resolved.clear();
      resolverAddresses = ['192.168.1.10'];
      failFirstSync503 = false;
      flipRestrictionOnFirstSync = false;
      onResolve = null;
      restrictWriter = null;
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      AppDatabase.ensureFactoryInitialized();
      await AppDatabase.instance.close();
      tmp = await Directory.systemTemp.createTemp('scripta_httprestrict_');
      AppDatabase.debugDatabasePathOverride = p.join(tmp.path, 'test.db');
      storage = _MemoryStorage();
      webdavServer = FakeWebDavServer();
    });

    tearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await AppDatabase.instance.close();
      AppDatabase.debugDatabasePathOverride = null;
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('toggle durante init: la pref stantia non sovrascrive la '
        'riattivazione (niente fail-open)', () async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_restrict_http_to_local_network': false,
      });
      // Init bloccata sulla lettura sessione, dopo aver letto la
      // pref (spenta): in quella finestra l'utente riattiva.
      storage.sessionGate = Completer<void>();
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await notifier.setRestrictHttpToLocalNetwork(true);
      expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
      storage.sessionGate!.complete();
      await notifier.initialized;
      expect(
        container.read(syncProvider).restrictHttpToLocalNetwork,
        isTrue,
        reason: 'init non deve ripristinare la pref stantia spenta',
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('scripta_restrict_http_to_local_network'), isTrue);
    });

    test('sessione http pubblico: riattivare la restrizione ferma la '
        'rete, sessione conservata; disattivando riprende', () async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_restrict_http_to_local_network': false,
      });
      resolverAddresses = ['8.8.8.8'];
      storage.session = const StoredSession(
        token: 'token',
        refreshToken: 'refresh',
        serverUrl: 'http://notes.example.com',
        username: 'mario',
        userId: 'u1',
      );
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(container.read(syncProvider).isAuthenticated, isTrue);
      expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);

      // Sync ammessa: hostname pubblico, nessun controllo privatezza.
      requests.clear();
      expect(await notifier.triggerSync(manual: true), isTrue);
      expect(requests.any((r) => r.contains('/api/v1/sync')), isTrue);

      // Riattivazione: nessuna rete, errore esplicito, sessione viva.
      await notifier.setRestrictHttpToLocalNetwork(true);
      requests.clear();
      resolved.clear();
      expect(await notifier.triggerSync(manual: true), isFalse);
      expect(requests, isEmpty);
      expect(resolved, isEmpty, reason: 'restrizione attiva: niente DNS');
      var state = container.read(syncProvider);
      expect(state.isAuthenticated, isTrue);
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpBlockedBySetting,
      );
      expect(storage.session, isNotNull);

      // Disattivazione: riprende senza ricollegare.
      await notifier.setRestrictHttpToLocalNetwork(false);
      expect(await notifier.triggerSync(manual: true), isTrue);
      state = container.read(syncProvider);
      expect(state.isAuthenticated, isTrue);
    });

    test('nome che risolve pubblico: sync automatica ammessa con '
        'restrizione spenta', () async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_restrict_http_to_local_network': false,
      });
      resolverAddresses = ['8.8.8.8'];
      storage.session = const StoredSession(
        token: 'token',
        refreshToken: 'refresh',
        serverUrl: 'http://nas.casa:8080',
        username: 'mario',
        userId: 'u1',
      );
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      requests.clear();
      expect(await notifier.triggerSync(manual: false), isTrue);
      expect(requests.any((r) => r.contains('/api/v1/sync')), isTrue);
      expect(container.read(syncProvider).isAuthenticated, isTrue);
    });

    test(
      'riattivazione a metà giro backend: motivo tipizzato '
      'httpBlockedBySetting, non URL invalido, sessione conservata',
      () async {
        SharedPreferences.setMockInitialValues({
          'scripta_sync_on_launch': false,
          'scripta_restrict_http_to_local_network': false,
        });
        storage.session = const StoredSession(
          token: 'token',
          refreshToken: 'refresh',
          serverUrl: 'http://notes.example.com',
          username: 'mario',
          userId: 'u1',
        );
        final container = makeContainer();
        final notifier = container.read(syncProvider.notifier);
        await notifier.initialized;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        requests.clear();
        // Prima richiesta del giro: 503 ritentabile; durante, l'utente
        // riattiva la restrizione. Il retry non deve partire e il
        // motivo è quello dello switch.
        failFirstSync503 = true;
        flipRestrictionOnFirstSync = true;
        expect(await notifier.triggerSync(manual: true), isFalse);
        expect(
          requests.where((r) => r.contains('/api/v1/sync')),
          hasLength(1),
          reason: 'solo la richiesta già in volo',
        );
        final state = container.read(syncProvider);
        expect(state.restrictHttpToLocalNetwork, isTrue);
        expect(state.isAuthenticated, isTrue);
        expect(state.isOnline, isFalse);
        expect(
          state.lastSyncMessageReason,
          SyncMessageReason.httpBlockedBySetting,
        );
        expect(storage.session, isNotNull);
      },
    );

    test('logout e settings con restrizione attiva su sessione '
        'pubblica: locale ok, revoca e push saltati, zero rete', () async {
      SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
      storage.session = const StoredSession(
        token: 'token',
        refreshToken: 'refresh',
        serverUrl: 'http://notes.example.com',
        username: 'mario',
        userId: 'u1',
      );
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
      expect(container.read(syncProvider).isAuthenticated, isTrue);
      requests.clear();
      expect(
        await notifier.pushUserSettings(const UserSettingsDto()),
        SyncSettingsPushOutcome.deferred,
      );
      expect(requests, isEmpty);
      await notifier.logout();
      expect(requests, isEmpty, reason: 'revoca saltata, nessuna rete');
      expect(container.read(syncProvider).isAuthenticated, isFalse);
      expect(storage.session, isNull);
    });

    test('login http pubblico con restrizione attiva: rifiuto '
        'tipizzato, zero rete, zero DNS', () async {
      SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
      expect(
        await notifier.login(
          serverUrl: 'http://notes.example.com',
          username: 'mario',
          password: 'password',
        ),
        isFalse,
      );
      expect(requests, isEmpty);
      expect(resolved, isEmpty);
      expect(
        container.read(syncProvider).lastSyncMessageReason,
        SyncMessageReason.httpBlockedBySetting,
      );
    });

    test('login http pubblico numerico con restrizione spenta: '
        'ammesso', () async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_restrict_http_to_local_network': false,
      });
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(
        await notifier.login(
          serverUrl: 'http://8.8.8.8:8080',
          username: 'mario',
          password: 'password',
        ),
        isTrue,
      );
      expect(
        requests.any(
          (r) => r.contains('http://8.8.8.8:8080/api/v1/auth/login'),
        ),
        isTrue,
      );
      expect(container.read(syncProvider).isAuthenticated, isTrue);
    });

    test('login backend flip durante conferma cambio account: nessun '
        'wipe, nessun salvataggio, sessione precedente intatta', () async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_restrict_http_to_local_network': false,
      });
      storage.session = const StoredSession(
        token: 'old-token',
        refreshToken: 'old-refresh',
        serverUrl: 'http://notes.example.com',
        username: 'mario',
        userId: 'u1',
      );
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(container.read(syncProvider).isAuthenticated, isTrue);
      // Nota locale della sessione attiva: il wipe da cambio
      // identità (host diverso, stesso userId del fake) la
      // cancellerebbe.
      await NotesDao().upsert(
        const NoteRow(
          id: '00000000-0000-4000-8000-000000000001',
          title: 'Nota locale',
          content: 'da conservare',
          folderId: null,
          isFavorite: false,
          isPinned: false,
          orderIndex: 0,
          createdAt: 1000,
          updatedAt: 2000,
          deletedAt: null,
        ),
      );
      requests.clear();
      var confirmCalled = false;
      expect(
        await notifier.login(
          serverUrl: 'http://other.example.com',
          username: 'mario',
          password: 'password',
          confirmAccountSwitch: (_) async {
            confirmCalled = true;
            // Dialog di wipe aperto (auth già riuscita): riattivare
            // ora deve fermare wipe e salvataggio, non solo il sync
            // successivo. La richiesta auth già partita prima del
            // flip non è annullabile: è l'unica rete verso il nuovo
            // host.
            await notifier.setRestrictHttpToLocalNetwork(true);
            return true;
          },
        ),
        isFalse,
      );
      expect(confirmCalled, isTrue, reason: 'wipe davvero in gioco');
      expect(
        requests.where(
          (r) => r.contains('http://other.example.com/api/v1/auth/login'),
        ),
        hasLength(1),
        reason: 'auth pre-flip non annullabile, nessuna rete dopo',
      );
      expect(
        requests.where((r) => r.contains('other.example.com')),
        hasLength(1),
        reason: 'nessun sync/settings verso il nuovo host',
      );
      final state = container.read(syncProvider);
      expect(state.isWebDav, isFalse);
      expect(state.isAuthenticated, isTrue);
      expect(state.username, 'mario', reason: 'sessione precedente intatta');
      expect(
        state.serverUrl,
        contains('notes.example.com'),
        reason: 'sessione precedente intatta',
      );
      expect(storage.session?.serverUrl, contains('notes.example.com'));
      expect(
        storage.session?.token,
        'old-token',
        reason: 'nuova sessione non salvata',
      );
      expect(
        (await NotesDao().getActive()).map((n) => n.content),
        contains('da conservare'),
        reason: 'nessun wipe',
      );
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpBlockedBySetting,
      );
    });

    test('persistenza: setter scrive la pref nuova, nuovo avvio la '
        'legge; pref vecchia ignorata', () async {
      SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
      await notifier.setRestrictHttpToLocalNetwork(false);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('scripta_restrict_http_to_local_network'), isFalse);
      container.dispose();

      final container2 = makeContainer();
      await container2.read(syncProvider.notifier).initialized;
      expect(container2.read(syncProvider).restrictHttpToLocalNetwork, isFalse);
      container2.dispose();

      // Consenso vecchio (solo nomi privati) NON ereditato: senza la
      // pref nuova la restrizione resta attiva anche se la vecchia
      // diceva blocco spento.
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_block_http_server_names': false,
      });
      final container3 = makeContainer();
      await container3.read(syncProvider.notifier).initialized;
      expect(container3.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    });

    test('persistenza switch fallita: retry, esito false in entrambe '
        'le direzioni, mai annullamento silenzioso', () async {
      SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
      var attempts = 0;
      restrictWriter = (value) async {
        attempts++;
        return attempts >= 2; // primo tentativo fallisce, retry ok
      };
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(await notifier.setRestrictHttpToLocalNetwork(false), isTrue);
      expect(attempts, 2);
      expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);

      // Disattivazione mai persistita: false e protezione di nuovo su.
      restrictWriter = (_) async => false;
      final container2 = makeContainer();
      final notifier2 = container2.read(syncProvider.notifier);
      await notifier2.initialized;
      expect(await notifier2.setRestrictHttpToLocalNetwork(false), isFalse);
      expect(container2.read(syncProvider).restrictHttpToLocalNetwork, isTrue);

      // Riattivazione mai persistita: false ma attiva in sessione.
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_restrict_http_to_local_network': false,
      });
      restrictWriter = (_) async => throw StateError('prefs giù');
      final container3 = makeContainer();
      final notifier3 = container3.read(syncProvider.notifier);
      await notifier3.initialized;
      expect(container3.read(syncProvider).restrictHttpToLocalNetwork, isFalse);
      expect(await notifier3.setRestrictHttpToLocalNetwork(true), isFalse);
      expect(container3.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    });

    test('dispose notifier: callback opt-in bridge azzerata', () async {
      SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
      final container = makeContainer();
      container.read(syncProvider.notifier);
      final bridge = container.read(attachmentSyncBridgeProvider);
      expect(bridge.allowHttpOutsideLocalAllowlist, isNotNull);
      container.dispose();
      expect(bridge.allowHttpOutsideLocalAllowlist, isNull);
    });

    test('WebDAV http pubblico con restrizione spenta: anteprima con '
        'avviso, collegamento riuscito', () async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_restrict_http_to_local_network': false,
      });
      webdavServer.seedCollection([
        'remote.php',
        'dav',
        'files',
        'user',
        'Scripta',
      ]);
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      bool? previewUnencryptedHttp;
      expect(
        await notifier.connectWebDav(
          url: 'http://cloud.example.com',
          username: 'user',
          password: 'app-password',
          confirmPreview: (preview) async {
            previewUnencryptedHttp = preview.isUnencryptedHttp;
            return true;
          },
        ),
        isTrue,
      );
      expect(previewUnencryptedHttp, isTrue);
      expect(webdavServer.requests, isNotEmpty);
      final state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.webdavIsUnencryptedHttp, isTrue);
    });

    test('WebDAV http pubblico con restrizione attiva: errore '
        'tipizzato, zero richieste', () async {
      SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(
        await notifier.connectWebDav(
          url: 'http://cloud.example.com',
          username: 'user',
          password: 'app-password',
        ),
        isFalse,
      );
      expect(webdavServer.requests, isEmpty);
      expect(resolved, isEmpty);
      expect(
        container.read(syncProvider).webdavConnectError,
        WebDavConnectError.httpBlockedBySetting,
      );
      expect(
        container.read(syncProvider).lastSyncMessageReason,
        SyncMessageReason.httpBlockedBySetting,
      );
    });

    // Sessione WebDAV http pubblico attiva (restrizione spenta):
    // base comune dei test di riattivazione/risoluzione.
    Future<ProviderContainer> connectWebDavPublicHttp() async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_restrict_http_to_local_network': false,
      });
      webdavServer.seedCollection([
        'remote.php',
        'dav',
        'files',
        'user',
        'Scripta',
      ]);
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(
        await notifier.connectWebDav(
          url: 'http://cloud.example.com',
          username: 'user',
          password: 'app-password',
          confirmPreview: (_) async => true,
        ),
        isTrue,
      );
      final state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.webdavIsUnencryptedHttp, isTrue);
      webdavServer.requests.clear();
      requests.clear();
      resolved.clear();
      return container;
    }

    test('WebDAV sessione attiva: riattivare la restrizione ferma il sync, '
        'zero richieste, sessione conservata; disattivando riprende', () async {
      final container = await connectWebDavPublicHttp();
      final notifier = container.read(syncProvider.notifier);

      await notifier.setRestrictHttpToLocalNetwork(true);
      expect(await notifier.triggerSync(manual: true), isFalse);
      expect(webdavServer.requests, isEmpty);
      expect(resolved, isEmpty, reason: 'restrizione attiva: niente DNS');
      var state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.webdavIsUnencryptedHttp, isTrue, reason: 'avviso resta');
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpBlockedBySetting,
      );
      expect(storage.webdav, isNotNull);

      await notifier.setRestrictHttpToLocalNetwork(false);
      expect(await notifier.triggerSync(manual: true), isTrue);
      state = container.read(syncProvider);
      expect(state.isAuthenticated, isTrue);
      expect(webdavServer.requests, isNotEmpty);
    });

    test('WebDAV nome che risolve pubblico al sync: ammesso con '
        'restrizione spenta', () async {
      final container = await connectWebDavPublicHttp();
      final notifier = container.read(syncProvider.notifier);

      resolverAddresses = ['8.8.8.8'];
      expect(await notifier.triggerSync(manual: true), isTrue);
      expect(webdavServer.requests, isNotEmpty);
      final state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(storage.webdav, isNotNull);
    });

    test('WebDAV riattivazione a metà giro: la richiesta in volo '
        'finisce, nessuna nuova richiesta in chiaro', () async {
      final container = await connectWebDavPublicHttp();
      final notifier = container.read(syncProvider.notifier);

      // L'utente riattiva la restrizione mentre la prima richiesta del
      // giro (GET manifest del no-op) è in volo: le PROPFIND
      // successive non devono partire.
      var flipped = false;
      webdavServer.intercept = (request) {
        if (!flipped) {
          flipped = true;
          unawaited(notifier.setRestrictHttpToLocalNetwork(true));
        }
        return null;
      };
      expect(await notifier.triggerSync(manual: true), isFalse);
      expect(webdavServer.requests, hasLength(1));
      expect(webdavServer.requests.single.method, 'GET');
      final state = container.read(syncProvider);
      expect(state.restrictHttpToLocalNetwork, isTrue);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.isOnline, isFalse);
      expect(state.webdavConnectError, WebDavConnectError.httpBlockedBySetting);
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpBlockedBySetting,
      );
      expect(storage.webdav, isNotNull);

      webdavServer.intercept = null;
      await notifier.setRestrictHttpToLocalNetwork(false);
      expect(await notifier.triggerSync(manual: true), isTrue);
    });

    test('WebDAV flip durante conferma anteprima: nessun salvataggio, '
        'nessun collegamento, errore tipizzato', () async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_restrict_http_to_local_network': false,
      });
      webdavServer.seedCollection([
        'remote.php',
        'dav',
        'files',
        'user',
        'Scripta',
      ]);
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(
        await notifier.connectWebDav(
          url: 'http://cloud.example.com',
          username: 'user',
          password: 'app-password',
          confirmPreview: (_) async {
            // Probe già riuscito: riattivare ora deve fermare la
            // fase distruttiva (wipe/salvataggio), non solo il sync.
            await notifier.setRestrictHttpToLocalNetwork(true);
            return true;
          },
        ),
        isFalse,
      );
      final state = container.read(syncProvider);
      expect(state.isAuthenticated, isFalse);
      expect(storage.webdav, isNull, reason: 'bundle non salvato');
      expect(state.webdavConnectError, WebDavConnectError.httpBlockedBySetting);
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpBlockedBySetting,
      );
    });

    test('WebDAV flip durante conferma cambio account: nessun wipe, '
        'nessun salvataggio, sessione precedente intatta', () async {
      final container = await connectWebDavPublicHttp();
      final notifier = container.read(syncProvider.notifier);
      // Nota locale della sessione attiva: il wipe da cambio
      // identità la cancellerebbe.
      await NotesDao().upsert(
        const NoteRow(
          id: '00000000-0000-4000-8000-000000000001',
          title: 'Nota locale',
          content: 'da conservare',
          folderId: null,
          isFavorite: false,
          isPinned: false,
          orderIndex: 0,
          createdAt: 1000,
          updatedAt: 2000,
          deletedAt: null,
        ),
      );
      var confirmCalled = false;
      expect(
        await notifier.connectWebDav(
          // Host diverso = identità diversa (wipe), stesso utente
          // perché il fake server ha credenziali fisse.
          url: 'http://other.example.com',
          username: 'user',
          password: 'app-password',
          confirmPreview: (_) async => true,
          confirmAccountSwitch: (_) async {
            confirmCalled = true;
            // Dialog di wipe aperto: riattivare ora deve fermare
            // wipe e salvataggio, non solo il sync successivo.
            await notifier.setRestrictHttpToLocalNetwork(true);
            return true;
          },
        ),
        isFalse,
      );
      expect(confirmCalled, isTrue, reason: 'wipe davvero in gioco');
      final state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.username, 'user', reason: 'sessione precedente intatta');
      expect(
        storage.webdav?.url,
        contains('cloud.example.com'),
        reason: 'bundle non salvato',
      );
      expect(
        (await NotesDao().getActive()).map((n) => n.content),
        contains('da conservare'),
        reason: 'nessun wipe',
      );
      expect(state.webdavConnectError, WebDavConnectError.httpBlockedBySetting);
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpBlockedBySetting,
      );
    });

    test('WebDAV watchdog flip tra gate e costruzione client: motivo '
        'tipizzato, non offline generico, sessione conservata', () async {
      final container = await connectWebDavPublicHttp();
      final notifier = container.read(syncProvider.notifier);
      // Lascia assestare la pump allegati del collegamento: il suo
      // gate automatico non deve consumare il flip né sovrascrivere
      // il motivo dopo il check.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      webdavServer.requests.clear();
      // Permesso negato al controllo, prompt concesso: il flip
      // avviene durante il prompt, tra gate e costruzione del
      // client del watchdog, che lancia l'errore tipizzato.
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'requestPermission') return false;
        unawaited(notifier.setRestrictHttpToLocalNetwork(true));
        return true;
      });
      expect(await notifier.checkConnection(manual: true), isFalse);
      expect(webdavServer.requests, isEmpty);
      final state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.isOnline, isFalse);
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpBlockedBySetting,
      );
      expect(storage.webdav, isNotNull);
    });

    test('WebDAV flip tra gate e costruzione client del giro: motivo '
        'tipizzato, non internalError, sessione conservata', () async {
      final container = await connectWebDavPublicHttp();
      final notifier = container.read(syncProvider.notifier);
      // Permesso negato al controllo: il gate risolve il nome
      // (locale) e poi chiede il prompt, concesso. Il flip avviene
      // durante la risoluzione, tra gate e costruzione del client.
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'requestPermission',
      );
      var flipped = false;
      onResolve = () {
        if (flipped) return;
        flipped = true;
        unawaited(notifier.setRestrictHttpToLocalNetwork(true));
      };
      expect(await notifier.triggerSync(manual: true), isFalse);
      expect(webdavServer.requests, isEmpty);
      final state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.webdavConnectError, WebDavConnectError.httpBlockedBySetting);
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpBlockedBySetting,
      );
      expect(storage.webdav, isNotNull);
    });
  });
}

class _MemoryStorage extends SecureStorageService {
  _MemoryStorage() : super(null);
  StoredSession? session;
  StoredWebDavCredentials? webdav;

  /// Se impostato, getSession attende: tiene l'init in volo dopo la
  /// lettura delle pref (test toggle durante init).
  Completer<void>? sessionGate;

  @override
  Future<void> saveSession(StoredSession s) async => session = s;
  @override
  Future<StoredSession?> getSession() async {
    await sessionGate?.future;
    return session;
  }

  @override
  Future<String?> getServerUrl() async => session?.serverUrl;
  @override
  Future<String?> getUsername() async => session?.username;
  @override
  Future<String?> getUserId() async => session?.userId;
  @override
  Future<void> saveServerUrl(String url) async {}
  @override
  Future<void> saveUserId(String userId) async {}
  @override
  Future<void> clearAuth({bool includeWebDav = true}) async {
    session = null;
    if (includeWebDav) webdav = null;
  }

  @override
  Future<void> saveWebDavCredentials(StoredWebDavCredentials c) async =>
      webdav = c;
  @override
  Future<StoredWebDavCredentials?> getWebDavCredentials() async => webdav;
  @override
  Future<void> clearWebDavCredentials() async => webdav = null;
}
