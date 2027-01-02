// Batch G1: gate rete locale su tutti i percorsi, messaggi tipizzati
// (permesso LAN / URL invalido), settings senza retry infinito,
// manuale accodato dopo fallimento, auth-blocked preservato.
//
// Fake che contano: ogni percorso negato deve produrre ZERO richieste
// di rete (backend e WebDAV) e il prompt (interactive=true) solo su
// azione esplicita.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart' show ThemeMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/sync_meta_dao.dart';
import 'package:scripta/core/services/local_network_permission_service.dart';
import 'package:scripta/core/services/secure_storage_provider.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:scripta/core/utils/server_url.dart';
import 'package:scripta/features/attachments/providers/attachment_services_provider.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/settings/providers/settings_provider.dart';
import 'package:scripta/features/sync/models/sync_config.dart';
import 'package:scripta/features/sync/models/sync_models.dart';
import 'package:scripta/features/sync/providers/sync_provider.dart';
import 'package:scripta/features/sync/providers/sync_settings_gateway.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_webdav_server.dart';
import 'support/wait_until.dart';

/// Gate LAN finto: registra solo le chiamate verso URL davvero locali
/// (stessa classificazione del servizio vero: pubblici/VPN non gated).
class FakeLan extends LocalNetworkPermissionService {
  bool denied = true;
  final List<bool> interactiveCalls = [];
  final List<String> urls = [];

  @override
  Future<LocalNetworkPermissionResult> ensureForUrl(
    String url, {
    required bool interactive,
  }) async {
    if (!isLocalNetworkServerUrl(url)) {
      return LocalNetworkPermissionResult.notNeeded;
    }
    interactiveCalls.add(interactive);
    urls.add(url);
    return denied
        ? LocalNetworkPermissionResult.denied
        : LocalNetworkPermissionResult.granted;
  }
}

class MemoryStorage extends SecureStorageService {
  MemoryStorage() : super(null);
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

class CountingApi {
  final List<String> requests = [];
  int loginStatus = 200;
  int syncCalls = 0;
  int settingsPuts = 0;

  /// Prima sync bloccata finché il test non la rilascia, poi 500.
  Completer<void>? blockFirstSync;

  http.Client get client => MockClient(_handle);

  Future<http.Response> _handle(http.Request request) async {
    const json200 = {'content-type': 'application/json'};
    final path = request.url.path;
    requests.add('${request.method} $path');
    switch (path) {
      case '/healthz':
        return http.Response('{}', 200, headers: json200);
      case '/api/v1/auth/login':
        if (loginStatus != 200) {
          return http.Response(
            json.encode({'error': 'richiesta rifiutata dal server'}),
            loginStatus,
            headers: json200,
          );
        }
        return http.Response(
          json.encode({
            'token': 'token',
            'refresh_token': 'refresh',
            'expires_at': 4102444800,
            'user_id': 'u1',
            'username': 'mario',
          }),
          200,
          headers: json200,
        );
      case '/api/v1/sync':
        syncCalls++;
        final gate = blockFirstSync;
        if (gate != null && syncCalls == 1) {
          await gate.future;
          return http.Response(
            json.encode({'error': 'boom'}),
            500,
            headers: json200,
          );
        }
        return http.Response(
          json.encode({
            'server_time': 1000,
            'full_resync': false,
            'folders': <Object>[],
            'notes': <Object>[],
            'caps': {'attachments': true},
          }),
          200,
          headers: json200,
        );
      case '/api/v1/user/settings':
        if (request.method == 'PUT') {
          settingsPuts++;
          return http.Response(request.body, 200, headers: json200);
        }
        return http.Response(
          json.encode({
            'theme': 'dark',
            'color_scheme': 'dark_teal',
            'language': 'it',
            'font_family': 'Inter',
            'font_size': 16,
            'line_spacing': 1.6,
            'layout': 'split',
          }),
          200,
          headers: json200,
        );
      case '/api/v1/ordering/reset':
        return http.Response(
          json.encode({'version': 1}),
          200,
          headers: json200,
        );
      default:
        return http.Response('{}', 200, headers: json200);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late FakeWebDavServer server;
  late MemoryStorage storage;
  late CountingApi api;
  late FakeLan lan;

  ProviderContainer makeContainer() {
    final service = SyncApiService(api.client);
    final container = ProviderContainer(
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
            localNetworkPermission: lan,
            webDavHttpClientFactory: () => server.client,
            retryWait: (_) async {},
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<(ProviderContainer, SyncNotifier)> seedBackend(String url) async {
    storage.session = StoredSession(
      token: 'token',
      refreshToken: 'refresh',
      serverUrl: url,
      username: 'mario',
      userId: 'u1',
    );
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    api.requests.clear();
    lan.interactiveCalls.clear();
    lan.urls.clear();
    return (container, notifier);
  }

  Future<(ProviderContainer, SyncNotifier)> seedWebDav(String url) async {
    server.seedCollection(['remote.php', 'dav', 'files', 'user', 'Scripta']);
    storage.webdav = StoredWebDavCredentials(
      url: url,
      username: 'user',
      appPassword: 'app-password',
      folder: 'Scripta',
    );
    await SyncMetaDao().setMetaValue('transport:v1:selected', 'webdav');
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    server.requests.clear();
    api.requests.clear();
    lan.interactiveCalls.clear();
    lan.urls.clear();
    return (container, notifier);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    tmp = await Directory.systemTemp.createTemp('scripta_g1_');
    AppDatabase.debugDatabasePathOverride = p.join(tmp.path, 'test.db');
    server = FakeWebDavServer();
    storage = MemoryStorage();
    api = CountingApi();
    lan = FakeLan();
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('login LAN negato: prompt, zero rete, reason dedicato', () async {
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;

    expect(
      await notifier.login(
        serverUrl: 'http://192.168.1.10:8080',
        username: 'mario',
        password: 'secret',
      ),
      isFalse,
    );
    expect(api.requests, isEmpty);
    expect(lan.interactiveCalls, [true]);
    final state = container.read(syncProvider);
    expect(
      state.lastSyncMessageReason,
      SyncMessageReason.localNetworkPermission,
    );
    expect(state.lastError, contains('rete locale'));
    expect(state.isAuthenticated, isFalse);
  });

  test(
    'login http pubblico: messaggio URL invalido, non errore server',
    () async {
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;

      expect(
        await notifier.login(
          serverUrl: 'http://sync.example.com',
          username: 'mario',
          password: 'secret',
        ),
        isFalse,
      );
      expect(api.requests, isEmpty, reason: 'URL rifiutato prima della rete');
      expect(lan.interactiveCalls, isEmpty);
      final state = container.read(syncProvider);
      expect(state.lastSyncMessageReason, SyncMessageReason.invalidUrl);
      expect(state.lastError, contains('https'));
    },
  );

  test('login 400 vero del server: resta errore server, non URL', () async {
    api.loginStatus = 400;
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;

    expect(
      await notifier.login(
        serverUrl: 'https://sync.example.com',
        username: 'mario',
        password: 'secret',
      ),
      isFalse,
    );
    expect(api.requests, hasLength(1));
    expect(
      container.read(syncProvider).lastSyncMessageReason,
      SyncMessageReason.serverError,
    );
  });

  for (final url in [
    'https://sync.example.com',
    'http://100.64.1.2:8080',
    'http://nas.tail1234.ts.net:8080',
  ]) {
    test('login $url: nessun gate LAN, percorso invariato', () async {
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;

      expect(
        await notifier.login(
          serverUrl: url,
          username: 'mario',
          password: 'secret',
        ),
        isTrue,
      );
      expect(lan.interactiveCalls, isEmpty);
      expect(api.requests, isNotEmpty);
      expect(container.read(syncProvider).isAuthenticated, isTrue);
    });
  }

  test(
    'backend LAN negato: automatici senza rete/prompt, espliciti con prompt, '
    'logout locale procede',
    () async {
      final (container, notifier) = await seedBackend(
        'http://192.168.1.10:8080',
      );

      // Pump sync automatico.
      expect(await notifier.triggerSync(manual: false), isFalse);
      expect(api.requests, isEmpty);
      expect(lan.interactiveCalls, [false]);
      expect(
        container.read(syncProvider).lastSyncMessageReason,
        SyncMessageReason.localNetworkPermission,
      );

      // Watchdog/check automatico.
      expect(await notifier.checkConnection(manual: false), isFalse);
      expect(api.requests, isEmpty);
      expect(lan.interactiveCalls, [false, false]);

      // Settings fetch/push: mai interattivi, push deferred.
      await notifier.fetchRemoteUserSettings();
      expect(
        await notifier.pushUserSettings(
          const UserSettingsDto(theme: 'dark', colorScheme: 'dark_teal'),
        ),
        SyncSettingsPushOutcome.deferred,
      );
      expect(api.requests, isEmpty);
      expect(lan.interactiveCalls, [false, false, false, false]);

      // Reset ordering: azione esplicita, prompt consentito.
      expect(await notifier.resetOrdering(), isFalse);
      expect(api.requests, isEmpty);
      expect(lan.interactiveCalls.last, isTrue);

      // Check manuale: prompt consentito, zero rete se negato.
      expect(await notifier.checkConnection(manual: true), isFalse);
      expect(api.requests, isEmpty);
      expect(lan.interactiveCalls.last, isTrue);

      // Logout: revoca saltata senza prompt, chiusura locale comunque.
      lan.interactiveCalls.clear();
      await notifier.logout();
      expect(api.requests, isEmpty);
      expect(lan.interactiveCalls, [false]);
      expect(container.read(syncProvider).isAuthenticated, isFalse);
    },
  );

  test(
    'logout-all LAN negato: revoca saltata, locale chiuso, no prompt',
    () async {
      final (container, notifier) = await seedBackend(
        'http://192.168.1.10:8080',
      );
      expect(await notifier.logoutAllDevices(), isFalse);
      expect(api.requests, isEmpty);
      expect(lan.interactiveCalls, [false]);
      expect(container.read(syncProvider).isAuthenticated, isFalse);
    },
  );

  test('WebDAV LAN negato: sync/check/settings/reset/preview senza rete, '
      'prompt solo espliciti', () async {
    final (container, notifier) = await seedWebDav(
      'http://192.168.1.10/remote.php/dav/files/user/Scripta',
    );
    expect(container.read(syncProvider).isAuthenticated, isTrue);

    expect(await notifier.triggerSync(manual: false), isFalse);
    expect(server.requests, isEmpty);
    expect(lan.interactiveCalls, [false]);
    expect(
      container.read(syncProvider).lastSyncMessageReason,
      SyncMessageReason.localNetworkPermission,
    );

    expect(await notifier.checkConnection(manual: false), isFalse);
    expect(server.requests, isEmpty);
    expect(lan.interactiveCalls, [false, false]);

    // Settings aspetto su WebDAV: unsupported, scarto senza rete.
    expect(
      await notifier.pushUserSettings(
        const UserSettingsDto(theme: 'dark', colorScheme: 'dark_teal'),
      ),
      SyncSettingsPushOutcome.unsupported,
    );
    await notifier.fetchRemoteUserSettings();
    expect(server.requests, isEmpty);
    expect(api.requests, isEmpty);
    expect(lan.interactiveCalls, [false, false]);

    // Check manuale e preview: espliciti, prompt consentito.
    expect(await notifier.checkConnection(manual: true), isFalse);
    expect(lan.interactiveCalls.last, isTrue);
    await expectLater(
      notifier.previewWebDavConnection(
        url: 'http://192.168.1.10/remote.php/dav/files/user',
        username: 'user',
        password: 'app-password',
      ),
      throwsA(
        isA<WebDavConnectException>().having(
          (e) => e.error,
          'error',
          WebDavConnectError.localNetworkPermissionDenied,
        ),
      ),
    );
    expect(lan.interactiveCalls.last, isTrue);
    expect(server.requests, isEmpty);

    // Reset ordering WebDAV: sync manuale esplicita, gate interattivo.
    expect(await notifier.resetOrdering(), isFalse);
    expect(lan.interactiveCalls.last, isTrue);
    expect(server.requests, isEmpty);

    // Logout WebDAV: solo locale, nessuna rete.
    await notifier.logout();
    expect(server.requests, isEmpty);
    expect(container.read(syncProvider).isAuthenticated, isFalse);
  });

  test('settings WebDAV: payload scartato, nessun timer di retry', () async {
    final (container, _) = await seedWebDav(
      'https://cloud.example.com/remote.php/dav/files/user/Scripta',
    );
    final settings = container.read(settingsProvider.notifier);
    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await waitUntil(() async => !settings.hasPendingRemotePush);
    expect(settings.hasPendingRemotePush, isFalse);
    expect(settings.hasRemotePushRetryTimer, isFalse);
    expect(server.requests, isEmpty);
    expect(api.requests, isEmpty);
  });

  test('settings LAN negato: pending senza timer; sync manuale riuscita '
      'lo invia (trigger naturale)', () async {
    final (container, notifier) = await seedBackend('http://192.168.1.10:8080');
    final settings = container.read(settingsProvider.notifier);
    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(settings.hasPendingRemotePush, isTrue);
    expect(settings.hasRemotePushRetryTimer, isFalse);
    expect(api.requests, isEmpty);
    expect(lan.interactiveCalls, everyElement(isFalse));

    lan.denied = false;
    expect(await notifier.triggerSync(), isTrue);
    await waitUntil(() async => api.settingsPuts == 1);
    await waitUntil(() async => !settings.hasPendingRemotePush);
    expect(settings.hasRemotePushRetryTimer, isFalse);
  });

  test('manuale accodato dopo fallimento: servito una volta sola', () async {
    final (container, notifier) = await seedBackend('https://sync.example.com');
    api.blockFirstSync = Completer<void>();
    final first = notifier.triggerSync(manual: false);
    await waitUntil(() async => api.syncCalls == 1);

    // Due tocchi manuali durante il giro: una sola richiesta accodata.
    expect(await notifier.triggerSync(), isFalse);
    expect(await notifier.triggerSync(), isFalse);

    api.blockFirstSync!.complete();
    expect(await first, isFalse, reason: 'primo giro fallisce (500)');

    await waitUntil(() async => api.syncCalls == 2);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(api.syncCalls, 2, reason: 'manuale servito una volta, no loop');
    expect(
      container.read(syncProvider).lastSyncMessageKind,
      SyncMessageKind.success,
    );
  });

  test('auth-blocked: gate LAN negato non azzera; reconnect password '
      'sbagliata preserva il blocco con sessione vecchia intatta', () async {
    lan.denied = false;
    final (container, notifier) = await seedWebDav(
      'http://192.168.1.10/remote.php/dav/files/user/Scripta',
    );

    // 401 sul giro manuale: auth-blocked.
    server.intercept = (_) => http.Response('', 401);
    expect(await notifier.triggerSync(), isFalse);
    expect(
      container.read(syncProvider).lastSyncMessageReason,
      SyncMessageReason.auth,
    );
    server.intercept = null;
    server.requests.clear();
    lan.interactiveCalls.clear();

    // Gate negato: manuale e check manuale fermi senza rete.
    lan.denied = true;
    expect(await notifier.triggerSync(), isFalse);
    expect(
      container.read(syncProvider).lastSyncMessageReason,
      SyncMessageReason.localNetworkPermission,
    );
    expect(await notifier.checkConnection(manual: true), isFalse);
    expect(server.requests, isEmpty);
    expect(lan.interactiveCalls, [true, true]);

    // Automatici ancora bloccati: il blocco non è stato azzerato.
    lan.denied = false;
    expect(await notifier.triggerSync(manual: false), isFalse);
    expect(await notifier.checkConnection(manual: false), isFalse);
    expect(server.requests, isEmpty);

    // Reconnect con password sbagliata: sessione vecchia intatta,
    // blocco preservato.
    expect(
      await notifier.connectWebDav(
        url: 'http://192.168.1.10/remote.php/dav/files/user',
        username: 'user',
        password: 'wrong-password',
        confirmPreview: (_) async => true,
      ),
      isFalse,
    );
    expect(container.read(syncProvider).isAuthenticated, isTrue);
    expect(storage.webdav?.appPassword, 'app-password');
    server.requests.clear();
    expect(await notifier.triggerSync(manual: false), isFalse);
    expect(await notifier.checkConnection(manual: false), isFalse);
    expect(server.requests, isEmpty, reason: 'blocco preservato');

    // Il manuale ritenta davvero (tentativo effettivo dopo gate).
    expect(await notifier.triggerSync(), isTrue);
    expect(server.requests, isNotEmpty);
  });
}
