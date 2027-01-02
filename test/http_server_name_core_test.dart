// Core dello switch "Blocca HTTP non cifrato verso nomi di server":
// forma URL, gate con risoluzione fail-closed (resolver fake, mai
// rete reale), persistenza e comportamento con sessione attiva.
// UI/dialog/l10n dello switch hanno i loro widget test separati.

import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/services/local_network_permission_service.dart';
import 'package:scripta/core/services/secure_storage_provider.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:scripta/core/utils/server_url.dart';
import 'package:scripta/features/attachments/providers/attachment_services_provider.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/sync/models/sync_config.dart';
import 'package:scripta/features/sync/providers/sync_provider.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';
import 'package:scripta/features/sync/webdav/webdav_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_webdav_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('cleanServerUrl / httpServerNameHost', () {
    test('blocco attivo (default): nome http rifiutato', () {
      expect(
        () => cleanServerUrl('http://nas.casa:8080'),
        throwsA(
          isA<ServerUrlException>().having(
            (e) => e.problem,
            'problem',
            ServerUrlProblem.insecure,
          ),
        ),
      );
    });

    test('opt-in: nome http ammesso in forma, normalizzato', () {
      expect(
        cleanServerUrl('http://NAS.Casa.:8080/', allowHttpServerName: true),
        'http://nas.casa:8080',
      );
      expect(
        cleanServerUrl('http://nas:8080', allowHttpServerName: true),
        'http://nas:8080',
      );
      expect(
        cleanServerUrl('http://nas_casa:8080', allowHttpServerName: true),
        'http://nas_casa:8080',
      );
    });

    test('opt-in non apre mai pubblico o forme ambigue', () {
      for (final url in [
        'http://8.8.8.8:8080',
        'http://[2001:db8::1]:8080',
        'http://3232235521:8080',
        'http://0x7f000001:8080',
        'http://192.168.001.1:8080',
        'http://192.168.1:8080',
        'http://0177.0.0.1:8080',
        'http://nas.123:8080',
        'http://999.999.999.999:8080',
      ]) {
        expect(
          () => cleanServerUrl(url, allowHttpServerName: true),
          throwsA(isA<ServerUrlException>()),
          reason: url,
        );
        expect(httpServerNameHost(url), isNull, reason: url);
      }
    });

    test('httpServerNameHost: solo nomi http non classificati', () {
      expect(httpServerNameHost('http://nas.casa:8080'), 'nas.casa');
      expect(httpServerNameHost('https://nas.casa'), isNull);
      expect(httpServerNameHost('http://192.168.1.10'), isNull);
      expect(httpServerNameHost('http://nas.local'), isNull);
      expect(httpServerNameHost('http://localhost'), isNull);
      expect(httpServerNameHost('http://100.64.1.2'), isNull);
    });

    test('avviso non cifrato: nome solo con opt-in', () {
      expect(isLanHttpServerUrl('http://nas.casa'), isFalse);
      expect(
        isLanHttpServerUrl('http://nas.casa', allowHttpServerName: true),
        isTrue,
      );
      expect(
        isLanHttpServerUrl('http://8.8.8.8', allowHttpServerName: true),
        isFalse,
      );
    });

    test('isPrivateResolvedAddress: privati sì, resto no', () {
      for (final ip in [
        '10.0.0.5',
        '172.16.0.5',
        '172.31.255.1',
        '192.168.1.10',
        '169.254.1.1',
        '100.64.1.2',
        '100.127.1.2',
        '127.0.0.1',
        '127.5.0.1',
        '::1',
        'fd00::1',
        'fe80::1',
        '::ffff:192.168.1.10',
      ]) {
        expect(
          isPrivateResolvedAddress(InternetAddress(ip).rawAddress),
          isTrue,
          reason: ip,
        );
      }
      for (final ip in [
        '8.8.8.8',
        '172.32.0.1',
        '100.128.1.2',
        '192.0.2.1',
        '198.18.0.1',
        '224.0.0.1',
        '0.0.0.0',
        '2001:db8::1',
        '64:ff9b::192.168.1.10',
        '::ffff:8.8.8.8',
        '::',
      ]) {
        expect(
          isPrivateResolvedAddress(InternetAddress(ip).rawAddress),
          isFalse,
          reason: ip,
        );
      }
      expect(isPrivateResolvedAddress([192, 168, 1]), isFalse);
      expect(isPrivateResolvedAddress([192, 168, 1, 300]), isFalse);
    });
  });

  group('gate LocalNetworkPermissionService', () {
    const channel = MethodChannel('io.github.scripta/local_network');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    final resolved = <String>[];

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
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return true;
      });
    });
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('blocco attivo: rifiuto senza DNS né canale', () async {
      expect(
        await service().ensureForUrl('http://nas.casa', interactive: true),
        LocalNetworkPermissionResult.httpNameBlockedBySetting,
      );
      expect(resolved, isEmpty);
      expect(calls, isEmpty);
    });

    test('blocco spento, privato: permesso come IP numerico', () async {
      expect(
        await service().ensureForUrl(
          'http://nas.casa',
          interactive: true,
          blockHttpServerNames: false,
        ),
        LocalNetworkPermissionResult.granted,
      );
      expect(resolved, ['nas.casa']);
      expect(calls, ['requestPermission']);

      calls.clear();
      expect(
        await service().ensureForUrl(
          'http://nas.casa',
          interactive: false,
          blockHttpServerNames: false,
        ),
        LocalNetworkPermissionResult.granted,
      );
      expect(calls, ['checkPermission'], reason: 'automatico: mai prompt');
    });

    test('blocco spento, solo CGNAT/loopback: nessun prompt', () async {
      for (final addresses in [
        ['100.64.1.2'],
        ['127.0.0.1'],
        ['100.64.1.2', '::1'],
      ]) {
        expect(
          await service(addresses: addresses).ensureForUrl(
            'http://nas.casa',
            interactive: true,
            blockHttpServerNames: false,
          ),
          LocalNetworkPermissionResult.notNeeded,
          reason: '$addresses',
        );
      }
      expect(calls, isEmpty);
    });

    test('pubblico, misto, vuoto, fallito, lento: fail-closed', () async {
      final cases = <LocalNetworkPermissionService>[
        service(addresses: ['8.8.8.8']),
        service(addresses: ['192.168.1.10', '8.8.8.8']),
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
            'http://nas.casa',
            interactive: true,
            blockHttpServerNames: false,
          ),
          LocalNetworkPermissionResult.httpNameNotPrivate,
        );
      }
      expect(calls, isEmpty, reason: 'mai prompt per destinazione vietata');
    });

    test('non-Android: risoluzione vale comunque', () async {
      expect(
        await service(isAndroid: false).ensureForUrl(
          'http://nas.casa',
          interactive: true,
          blockHttpServerNames: false,
        ),
        LocalNetworkPermissionResult.notNeeded,
      );
      expect(
        await service(isAndroid: false, addresses: ['8.8.8.8']).ensureForUrl(
          'http://nas.casa',
          interactive: true,
          blockHttpServerNames: false,
        ),
        LocalNetworkPermissionResult.httpNameNotPrivate,
      );
      expect(calls, isEmpty);
    });
  });

  group('client WebDAV: callback riletto per-richiesta', () {
    const baseSegments = ['remote.php', 'dav', 'files', 'user', 'Scripta'];
    const baseUrl = 'http://nas.casa:8080/remote.php/dav/files/user/Scripta';
    final blocked = throwsA(
      isA<WebDavConnectException>().having(
        (e) => e.error,
        'error',
        WebDavConnectError.httpNameBlockedBySetting,
      ),
    );

    test('riattivazione a client costruito: nessuna nuova richiesta '
        '(PROPFIND, download e upload streaming allegati)', () async {
      final server = FakeWebDavServer()..seedCollection(baseSegments);
      var allow = true;
      final client = WebDavClient(
        baseUrl: baseUrl,
        username: 'user',
        password: 'app-password',
        httpClient: server.client,
        allowHttpServerName: () => allow,
      );
      await client.propfind(const [], depth: 0);
      expect(server.requests, hasLength(1));
      expect(client.isLanHttp, isTrue);

      // Riattivazione: il client già costruito non manda più nulla
      // in chiaro, in nessun percorso di invio.
      allow = false;
      expect(
        client.isLanHttp,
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

    test('riattivazione durante upload allegato: il PUT temp in volo '
        'finisce, MOVE e cleanup non partono', () async {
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
        allowHttpServerName: () => allow,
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
    const channel = MethodChannel('io.github.scripta/local_network');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    ProviderContainer makeContainer() {
      late final ProviderContainer container;
      final service = SyncApiService(
        MockClient((request) async {
          requests.add('${request.method} ${request.url}');
          const json200 = {'content-type': 'application/json'};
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
        () => !container.read(syncProvider).blockHttpServerNames,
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
                  return [
                    for (final a in resolverAddresses) InternetAddress(a),
                  ];
                },
              ),
              webDavHttpClientFactory: () => webdavServer.client,
              retryWait: (_) async {},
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
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      AppDatabase.ensureFactoryInitialized();
      await AppDatabase.instance.close();
      tmp = await Directory.systemTemp.createTemp('scripta_httpname_');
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

    test('sessione http-nome: riattivare il blocco ferma la rete, '
        'sessione conservata; disattivando riprende', () async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_block_http_server_names': false,
      });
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
      expect(container.read(syncProvider).isAuthenticated, isTrue);
      expect(container.read(syncProvider).blockHttpServerNames, isFalse);

      // Sync ammessa: nome privato, richiesta vera.
      requests.clear();
      expect(await notifier.triggerSync(manual: true), isTrue);
      expect(requests.any((r) => r.contains('/api/v1/sync')), isTrue);

      // Riattivazione: nessuna rete, errore esplicito, sessione viva.
      await notifier.setBlockHttpServerNames(true);
      requests.clear();
      resolved.clear();
      expect(await notifier.triggerSync(manual: true), isFalse);
      expect(requests, isEmpty);
      expect(resolved, isEmpty, reason: 'blocco attivo: niente DNS');
      var state = container.read(syncProvider);
      expect(state.isAuthenticated, isTrue);
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpNameBlockedBySetting,
      );
      expect(storage.session, isNotNull);

      // Disattivazione: riprende senza ricollegare.
      await notifier.setBlockHttpServerNames(false);
      expect(await notifier.triggerSync(manual: true), isTrue);
      state = container.read(syncProvider);
      expect(state.isAuthenticated, isTrue);
    });

    test('nome che risolve pubblico: sync fermata, zero rete', () async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_block_http_server_names': false,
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
      expect(await notifier.triggerSync(manual: false), isFalse);
      expect(requests, isEmpty);
      expect(
        container.read(syncProvider).lastSyncMessageReason,
        SyncMessageReason.httpNameNotPrivate,
      );
      expect(container.read(syncProvider).isAuthenticated, isTrue);
    });

    test('login http-nome col blocco attivo: rifiuto tipizzato, '
        'zero rete, zero DNS', () async {
      SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(container.read(syncProvider).blockHttpServerNames, isTrue);
      expect(
        await notifier.login(
          serverUrl: 'http://nas.casa:8080',
          username: 'mario',
          password: 'password',
        ),
        isFalse,
      );
      expect(requests, isEmpty);
      expect(resolved, isEmpty);
      expect(
        container.read(syncProvider).lastSyncMessageReason,
        SyncMessageReason.httpNameBlockedBySetting,
      );
    });

    test('persistenza: setter scrive la pref, nuovo avvio la legge', () async {
      SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(container.read(syncProvider).blockHttpServerNames, isTrue);
      await notifier.setBlockHttpServerNames(false);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('scripta_block_http_server_names'), isFalse);
      container.dispose();

      final container2 = makeContainer();
      await container2.read(syncProvider.notifier).initialized;
      expect(container2.read(syncProvider).blockHttpServerNames, isFalse);
    });

    test('WebDAV http-nome col blocco spento e nome privato: '
        'anteprima con avviso, collegamento riuscito', () async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_block_http_server_names': false,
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
      bool? previewLanHttp;
      expect(
        await notifier.connectWebDav(
          url: 'http://nas.casa:8080',
          username: 'user',
          password: 'app-password',
          confirmPreview: (preview) async {
            previewLanHttp = preview.isLanHttp;
            return true;
          },
        ),
        isTrue,
      );
      expect(previewLanHttp, isTrue);
      expect(webdavServer.requests, isNotEmpty);
      final state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.webdavIsLanHttp, isTrue);
    });

    test('WebDAV http-nome col blocco attivo: errore tipizzato, '
        'zero richieste', () async {
      SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(
        await notifier.connectWebDav(
          url: 'http://nas.casa:8080',
          username: 'user',
          password: 'app-password',
        ),
        isFalse,
      );
      expect(webdavServer.requests, isEmpty);
      expect(resolved, isEmpty);
      expect(
        container.read(syncProvider).webdavConnectError,
        WebDavConnectError.httpNameBlockedBySetting,
      );
      expect(
        container.read(syncProvider).lastSyncMessageReason,
        SyncMessageReason.httpNameBlockedBySetting,
      );
    });

    // Sessione WebDAV http-nome attiva (blocco spento, nome privato):
    // base comune dei tre test di riattivazione/risoluzione.
    Future<ProviderContainer> connectWebDavHttpName() async {
      SharedPreferences.setMockInitialValues({
        'scripta_sync_on_launch': false,
        'scripta_block_http_server_names': false,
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
          url: 'http://nas.casa:8080',
          username: 'user',
          password: 'app-password',
          confirmPreview: (_) async => true,
        ),
        isTrue,
      );
      final state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.webdavIsLanHttp, isTrue);
      webdavServer.requests.clear();
      requests.clear();
      resolved.clear();
      return container;
    }

    test('WebDAV sessione attiva: riattivare il blocco ferma il sync, '
        'zero richieste, sessione conservata; disattivando riprende', () async {
      final container = await connectWebDavHttpName();
      final notifier = container.read(syncProvider.notifier);

      await notifier.setBlockHttpServerNames(true);
      expect(await notifier.triggerSync(manual: true), isFalse);
      expect(webdavServer.requests, isEmpty);
      expect(resolved, isEmpty, reason: 'blocco attivo: niente DNS');
      var state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.webdavIsLanHttp, isTrue, reason: 'avviso resta');
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpNameBlockedBySetting,
      );
      expect(storage.webdav, isNotNull);

      await notifier.setBlockHttpServerNames(false);
      expect(await notifier.triggerSync(manual: true), isTrue);
      state = container.read(syncProvider);
      expect(state.isAuthenticated, isTrue);
      expect(webdavServer.requests, isNotEmpty);
    });

    test('WebDAV nome che risolve pubblico al sync: zero richieste, '
        'sessione conservata', () async {
      final container = await connectWebDavHttpName();
      final notifier = container.read(syncProvider.notifier);

      resolverAddresses = ['8.8.8.8'];
      expect(await notifier.triggerSync(manual: true), isFalse);
      expect(webdavServer.requests, isEmpty);
      // Gate del giro (ed eventuale pump allegati): solo risoluzione
      // del nome, nessuna richiesta.
      expect(resolved, isNotEmpty);
      expect(resolved.toSet(), {'nas.casa'});
      final state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.lastSyncMessageReason, SyncMessageReason.httpNameNotPrivate);
      expect(storage.webdav, isNotNull);

      resolverAddresses = ['192.168.1.10'];
      expect(await notifier.triggerSync(manual: true), isTrue);
    });

    test('WebDAV riattivazione a metà giro: la richiesta in volo '
        'finisce, nessuna nuova richiesta in chiaro', () async {
      final container = await connectWebDavHttpName();
      final notifier = container.read(syncProvider.notifier);

      // L'utente riattiva il blocco mentre la prima richiesta del
      // giro (GET manifest del no-op) è in volo: le PROPFIND
      // successive non devono partire.
      var flipped = false;
      webdavServer.intercept = (request) {
        if (!flipped) {
          flipped = true;
          unawaited(notifier.setBlockHttpServerNames(true));
        }
        return null;
      };
      expect(await notifier.triggerSync(manual: true), isFalse);
      expect(webdavServer.requests, hasLength(1));
      expect(webdavServer.requests.single.method, 'GET');
      final state = container.read(syncProvider);
      expect(state.blockHttpServerNames, isTrue);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isTrue);
      expect(state.isOnline, isFalse);
      expect(
        state.webdavConnectError,
        WebDavConnectError.httpNameBlockedBySetting,
      );
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.httpNameBlockedBySetting,
      );
      expect(storage.webdav, isNotNull);

      webdavServer.intercept = null;
      await notifier.setBlockHttpServerNames(false);
      expect(await notifier.triggerSync(manual: true), isTrue);
    });
  });
}

class _MemoryStorage extends SecureStorageService {
  _MemoryStorage() : super(null);
  StoredSession? session;
  StoredWebDavCredentials? webdav;

  @override
  Future<void> saveSession(StoredSession s) async => session = s;
  @override
  Future<StoredSession?> getSession() async => session;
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
