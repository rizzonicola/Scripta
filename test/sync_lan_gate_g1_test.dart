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
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/core/database/sync_meta_dao.dart';
import 'package:scripta/core/services/local_network_permission_service.dart';
import 'package:scripta/core/services/secure_storage_provider.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:scripta/core/utils/server_url.dart';
import 'package:scripta/features/attachments/providers/attachment_services_provider.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/attachments/services/attachment_transfer_service.dart'
    show TransferError;
import 'package:scripta/features/settings/providers/settings_provider.dart';
import 'package:scripta/features/sync/models/sync_config.dart';
import 'package:scripta/features/sync/models/sync_models.dart';
import 'package:scripta/features/sync/providers/sync_provider.dart';
import 'package:scripta/features/sync/providers/sync_settings_gateway.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';
import 'package:scripta/features/sync/webdav/webdav_errors.dart'
    show WebDavErrorKind;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_webdav_server.dart';
import 'support/wait_until.dart';

/// Gate LAN finto: registra solo le chiamate verso URL davvero locali
/// (stessa classificazione del servizio vero: pubblici/VPN non gated).
class FakeLan extends LocalNetworkPermissionService {
  bool denied = true;
  final List<bool> interactiveCalls = [];
  final List<String> urls = [];

  /// Gate locale bloccato finché il test non lo rilascia (race
  /// switch-durante-gate).
  Completer<void>? gateBlock;

  @override
  Future<LocalNetworkPermissionResult> ensureForUrl(
    String url, {
    required bool interactive,
    bool blockHttpServerNames = true,
  }) async {
    if (!isLocalNetworkServerUrl(url)) {
      return LocalNetworkPermissionResult.notNeeded;
    }
    interactiveCalls.add(interactive);
    urls.add(url);
    // One-shot: solo la prima chiamata resta bloccata, le successive
    // (es. il login dello switch durante il gate) passano.
    final block = gateBlock;
    gateBlock = null;
    await block?.future;
    return denied
        ? LocalNetworkPermissionResult.denied
        : LocalNetworkPermissionResult.granted;
  }
}

class MemoryStorage extends SecureStorageService {
  MemoryStorage() : super(null);
  StoredSession? session;
  StoredWebDavCredentials? webdav;

  /// saveSession lancia (fallimento storage dopo destructiveStarted).
  bool failSaveSession = false;

  /// Prima lettura credenziali WebDAV bloccata finché rilasciata
  /// (one-shot: le letture successive passano).
  Completer<void>? blockNextWebDavRead;
  bool webDavReadBlocked = false;

  @override
  Future<void> saveSession(StoredSession s) async {
    if (failSaveSession) throw StateError('storage boom');
    session = s;
  }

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
  Future<StoredWebDavCredentials?> getWebDavCredentials() async {
    // Snapshot a inizio lettura: una lettura concorrente con la
    // rimozione del bundle può restituire le credenziali vecchie.
    final snapshot = webdav;
    final block = blockNextWebDavRead;
    if (block != null) {
      blockNextWebDavRead = null;
      webDavReadBlocked = true;
      await block.future;
    }
    return snapshot;
  }

  @override
  Future<void> clearWebDavCredentials() async => webdav = null;
}

class CountingApi {
  final List<String> requests = [];
  int loginStatus = 200;
  int syncCalls = 0;
  int settingsPuts = 0;
  int settingsPutStatus = 200;
  int healthCalls = 0;
  int healthStatus = 200;
  Completer<void>? blockHealth;
  int blockPutCall = -1;
  Completer<void>? putGate;
  final List<String> settingsPutBodies = [];
  final List<String?> settingsPutAuth = [];

  /// Prima sync bloccata finché il test non la rilascia, poi 500.
  Completer<void>? blockFirstSync;

  /// Risposta sync senza caps (server vecchio).
  bool syncCaps = true;

  /// Ogni sync bloccata su un gate rilasciabile in sequenza, poi 200.
  bool blockSyncs = false;
  final List<Completer<void>> syncGates = [];

  http.Client get client => MockClient(_handle);

  Future<http.Response> _handle(http.Request request) async {
    const json200 = {'content-type': 'application/json'};
    final path = request.url.path;
    requests.add('${request.method} $path');
    switch (path) {
      case '/healthz':
        healthCalls++;
        await blockHealth?.future;
        return http.Response('{}', healthStatus, headers: json200);
      case '/api/v1/auth/login':
        if (loginStatus != 200) {
          return http.Response(
            json.encode({'error': 'richiesta rifiutata dal server'}),
            loginStatus,
            headers: json200,
          );
        }
        final username =
            (json.decode(request.body) as Map<String, dynamic>)['username']
                as String;
        return http.Response(
          json.encode({
            'token': 'token-$username',
            'refresh_token': 'refresh',
            'expires_at': 4102444800,
            'user_id': 'uid-$username',
            'username': username,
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
        if (blockSyncs) {
          final syncGate = Completer<void>();
          syncGates.add(syncGate);
          await syncGate.future;
        }
        return http.Response(
          json.encode({
            'server_time': 1000,
            'full_resync': false,
            'folders': <Object>[],
            'notes': <Object>[],
            if (syncCaps) 'caps': {'attachments': true},
          }),
          200,
          headers: json200,
        );
      case '/api/v1/user/settings':
        if (request.method == 'PUT') {
          settingsPuts++;
          settingsPutBodies.add(request.body);
          settingsPutAuth.add(request.headers['authorization']);
          if (settingsPuts == blockPutCall) {
            putGate = Completer<void>();
            await putGate!.future;
          }
          if (settingsPutStatus != 200) {
            return http.Response(
              json.encode({'error': 'boom'}),
              settingsPutStatus,
              headers: json200,
            );
          }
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

/// Gateway settings finto: primo invio bloccato poi unsupported,
/// successivi registrati e unsupported. Serve il percorso unsupported
/// con modifica in debounce durante l'invio, non riproducibile in
/// modo deterministico dal trasporto vero (risposta immediata).
class FakeSettingsGateway implements SyncSettingsGateway {
  final List<UserSettingsDto> pushes = [];
  Completer<void>? firstPushGate;

  @override
  bool get isAuthenticated => true;

  @override
  Future<SyncSettingsPushOutcome> pushUserSettings(
    UserSettingsDto settings,
  ) async {
    pushes.add(settings);
    if (pushes.length == 1) await firstPushGate?.future;
    return SyncSettingsPushOutcome.unsupported;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late FakeWebDavServer server;
  late MemoryStorage storage;
  late CountingApi api;
  late FakeLan lan;
  bool webDavFactoryThrows = false;

  ProviderContainer makeContainer({LocalNetworkPermissionService? permission}) {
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
            localNetworkPermission: permission ?? lan,
            webDavHttpClientFactory: () {
              if (webDavFactoryThrows) {
                throw StateError('factory boom');
              }
              return server.client;
            },
            retryWait: (_) async {},
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<(ProviderContainer, SyncNotifier)> seedBackend(
    String url, {
    String username = 'mario',
    String userId = 'u1',
    String token = 'token',
  }) async {
    storage.session = StoredSession(
      token: token,
      refreshToken: 'refresh',
      serverUrl: url,
      username: username,
      userId: userId,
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
    webDavFactoryThrows = false;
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

  test('login https://nas.casa col servizio vero: DNS locale e prompt '
      'negato, zero rete; hostname pubblico passa', () async {
    // Servizio vero, canale nativo e resolver finti: l'hostname non
    // classificato che risolve in LAN deve essere gated come un IP
    // LAN, quello pubblico non deve vedere prompt.
    const channel = MethodChannel('io.github.scripta/local_network');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final nativeCalls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call.method);
      return false;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final resolvedHosts = <String>[];
    final container = makeContainer(
      permission: LocalNetworkPermissionService(
        isAndroid: true,
        resolver: (host) async {
          resolvedHosts.add(host);
          return [
            InternetAddress(host == 'nas.casa' ? '192.168.1.10' : '8.8.8.8'),
          ];
        },
      ),
    );
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;

    expect(
      await notifier.login(
        serverUrl: 'https://nas.casa:8443',
        username: 'mario',
        password: 'secret',
      ),
      isFalse,
    );
    expect(api.requests, isEmpty, reason: 'gate negato: zero rete');
    expect(nativeCalls, ['checkPermission', 'requestPermission']);
    expect(resolvedHosts, ['nas.casa']);
    expect(
      container.read(syncProvider).lastSyncMessageReason,
      SyncMessageReason.localNetworkPermission,
    );
    expect(container.read(syncProvider).isAuthenticated, isFalse);

    expect(
      await notifier.login(
        serverUrl: 'https://notes.example.com',
        username: 'mario',
        password: 'secret',
      ),
      isTrue,
    );
    expect(api.requests, isNotEmpty);
    // Pubblico: solo controlli (login + trigger automatici successivi),
    // nessun secondo prompt; ogni gate risolve senza cache.
    expect(nativeCalls.sublist(0, 3), [
      'checkPermission',
      'requestPermission',
      'checkPermission',
    ]);
    expect(
      nativeCalls.where((call) => call == 'requestPermission'),
      hasLength(1),
    );
    expect(resolvedHosts.sublist(0, 2), ['nas.casa', 'notes.example.com']);
    expect(resolvedHosts.sublist(2), everyElement('notes.example.com'));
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

  test('settings: payload accodato prima dello switch diretto non parte '
      'sulla nuova identità', () async {
    final (container, notifier) = await seedBackend(
      'https://sync.example.com',
      username: 'A',
      userId: 'uid-A',
      token: 'token-A',
    );
    final settings = container.read(settingsProvider.notifier);
    api.blockPutCall = 1;
    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await waitUntil(() async => api.settingsPuts == 1 && api.putGate != null);

    // Modifica accodata mentre la PUT di A è in volo, poi switch
    // diretto A -> B senza logout.
    await settings.setThemeMode(ThemeMode.light);
    settings.flushRemotePush();
    expect(
      await notifier.login(
        serverUrl: 'https://sync.example.com',
        username: 'B',
        password: 'secret',
        confirmAccountSwitch: (_) async => true,
      ),
      isTrue,
    );
    api.putGate!.complete();
    await waitUntil(() async => !settings.hasPendingRemotePush);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(api.settingsPuts, 1, reason: 'nessuna seconda PUT come B');
    expect(api.settingsPutAuth, ['Bearer token-A']);
    expect(container.read(syncProvider).username, 'B');
  });

  test('settings: modifica dopo lo switch, durante la vecchia PUT, '
      'viene inviata alla nuova identità', () async {
    final (container, notifier) = await seedBackend(
      'https://sync.example.com',
      username: 'A',
      userId: 'uid-A',
      token: 'token-A',
    );
    final settings = container.read(settingsProvider.notifier);
    api.blockPutCall = 1;
    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await waitUntil(() async => api.settingsPuts == 1 && api.putGate != null);

    expect(
      await notifier.login(
        serverUrl: 'https://sync.example.com',
        username: 'B',
        password: 'secret',
        confirmAccountSwitch: (_) async => true,
      ),
      isTrue,
    );
    // Modifica nata DOPO lo switch, con la PUT di A ancora in volo:
    // non deve essere persa dal discard né dal drain vecchio.
    await settings.setThemeMode(ThemeMode.system);
    settings.flushRemotePush();
    api.putGate!.complete();

    await waitUntil(() async => api.settingsPuts == 2);
    await waitUntil(() async => !settings.hasPendingRemotePush);
    expect(api.settingsPutAuth, ['Bearer token-A', 'Bearer token-B']);
    expect(api.settingsPutBodies.last, contains('"theme":"system"'));
  });

  test(
    'settings deferred: login diretto su altra identità lo scarta',
    () async {
      final (container, notifier) = await seedBackend(
        'http://192.168.1.10:8080',
        username: 'A',
        userId: 'uid-A',
        token: 'token-A',
      );
      final settings = container.read(settingsProvider.notifier);
      await settings.setThemeMode(ThemeMode.dark);
      settings.flushRemotePush();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(settings.hasPendingRemotePush, isTrue);
      expect(api.settingsPuts, 0);

      lan.denied = false;
      expect(
        await notifier.login(
          serverUrl: 'https://sync.example.com',
          username: 'B',
          password: 'secret',
          confirmAccountSwitch: (_) async => true,
        ),
        isTrue,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(api.settingsPuts, 0, reason: 'deferred di A mai inviato a B');
      expect(settings.hasPendingRemotePush, isFalse);
    },
  );

  test('settings deferred: connect WebDAV diretto lo scarta anche se '
      'il primo giro fallisce', () async {
    final (container, notifier) = await seedBackend(
      'http://192.168.1.10:8080',
      username: 'A',
      userId: 'uid-A',
      token: 'token-A',
    );
    final settings = container.read(settingsProvider.notifier);
    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(settings.hasPendingRemotePush, isTrue);

    lan.denied = false;
    server.seedCollection(['remote.php', 'dav', 'files', 'user', 'Scripta']);
    // Il primo giro WebDAV fallisce sul PUT del manifest: nessun
    // flush naturale che mascheri un deferred sopravvissuto.
    server.intercept = (request) =>
        request.method == 'PUT' ? http.Response('', 500) : null;
    expect(
      await notifier.connectWebDav(
        url: 'https://cloud.example.com/remote.php/dav/files/user',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => true,
        confirmAccountSwitch: (_) async => true,
      ),
      isTrue,
    );
    expect(container.read(syncProvider).isWebDav, isTrue);
    expect(settings.hasPendingRemotePush, isFalse);
    expect(api.settingsPuts, 0);
  });

  test('auth-blocked: costruzione client fallita nel check manuale '
      'non azzera il blocco', () async {
    lan.denied = false;
    final (container, notifier) = await seedWebDav(
      'http://192.168.1.10/remote.php/dav/files/user/Scripta',
    );
    server.intercept = (_) => http.Response('', 401);
    expect(await notifier.triggerSync(), isFalse);
    expect(
      container.read(syncProvider).lastSyncMessageReason,
      SyncMessageReason.auth,
    );
    server.intercept = null;
    server.requests.clear();

    webDavFactoryThrows = true;
    expect(await notifier.checkConnection(manual: true), isFalse);
    webDavFactoryThrows = false;
    server.requests.clear();

    // Blocco intatto: l'automatico non parte, il manuale sì.
    expect(await notifier.checkConnection(manual: false), isFalse);
    expect(server.requests, isEmpty);
    expect(await notifier.checkConnection(manual: true), isTrue);
    expect(server.requests, isNotEmpty);
  });

  test('checkConnection: switch durante il gate, niente health né '
      'esito stale sulla nuova sessione', () async {
    final (container, notifier) = await seedBackend(
      'http://192.168.1.10:8080',
      username: 'A',
      userId: 'uid-A',
      token: 'token-A',
    );
    lan.denied = false;
    final gateBlock = Completer<void>();
    lan.gateBlock = gateBlock;
    api.healthCalls = 0;
    final check = notifier.checkConnection(manual: true);
    await waitUntil(() async => lan.interactiveCalls.length == 1);

    expect(
      await notifier.login(
        serverUrl: 'https://sync.example.com',
        username: 'B',
        password: 'secret',
        confirmAccountSwitch: (_) async => true,
      ),
      isTrue,
    );
    gateBlock.complete();

    expect(await check, isFalse);
    expect(api.healthCalls, 0, reason: 'niente health sul vecchio server');
    final state = container.read(syncProvider);
    expect(state.username, 'B');
    expect(state.isOnline, isTrue);
  });

  test('checkConnection: switch durante health fallita, niente retry '
      'sul vecchio server', () async {
    final (container, notifier) = await seedBackend(
      'https://sync.example.com',
      username: 'A',
      userId: 'uid-A',
      token: 'token-A',
    );
    api.healthCalls = 0;
    api.healthStatus = 500;
    api.blockHealth = Completer<void>();
    final check = notifier.checkConnection(manual: true);
    await waitUntil(() async => api.healthCalls == 1);

    expect(
      await notifier.login(
        serverUrl: 'https://sync.example.com',
        username: 'B',
        password: 'secret',
        confirmAccountSwitch: (_) async => true,
      ),
      isTrue,
    );
    api.blockHealth!.complete();
    api.blockHealth = null;

    // Completa subito: un retry aspetterebbe _retryDelay (1,5 s).
    expect(await check.timeout(const Duration(milliseconds: 500)), isFalse);
    expect(api.healthCalls, 1);
    final state = container.read(syncProvider);
    expect(state.username, 'B');
    expect(state.isOnline, isTrue, reason: 'esito stale non scritto su B');
  });

  test('checkConnection: dispose durante health, niente retry', () async {
    final (container, notifier) = await seedBackend('https://sync.example.com');
    api.healthCalls = 0;
    api.healthStatus = 500;
    api.blockHealth = Completer<void>();
    final check = notifier.checkConnection(manual: true);
    await waitUntil(() async => api.healthCalls == 1);

    container.dispose();
    api.blockHealth!.complete();
    api.blockHealth = null;

    expect(await check.timeout(const Duration(milliseconds: 500)), isFalse);
    expect(api.healthCalls, 1);
  });

  test('settings: timer retry cancellato da deferred e da sent', () async {
    final (container, _) = await seedBackend('http://192.168.1.10:8080');
    final settings = container.read(settingsProvider.notifier);
    lan.denied = false;
    api.settingsPutStatus = 500;
    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await waitUntil(() async => settings.hasRemotePushRetryTimer);

    // Flush successivo fermato dal gate: deferred, timer cancellato.
    lan.denied = true;
    settings.flushRemotePush();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(settings.hasPendingRemotePush, isTrue);
    expect(settings.hasRemotePushRetryTimer, isFalse);

    // Nuovo retryLater, poi invio riuscito: timer cancellato da sent.
    lan.denied = false;
    settings.flushRemotePush();
    await waitUntil(() async => settings.hasRemotePushRetryTimer);
    api.settingsPutStatus = 200;
    settings.flushRemotePush();
    await waitUntil(() async => !settings.hasPendingRemotePush);
    expect(settings.hasRemotePushRetryTimer, isFalse);
  });

  test('settings: flush naturali durante PUT non duplicano; modifica '
      'reale durante PUT viene inviata', () async {
    final (container, _) = await seedBackend('https://sync.example.com');
    final settings = container.read(settingsProvider.notifier);
    api.blockPutCall = 1;
    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await waitUntil(() async => api.settingsPuts == 1 && api.putGate != null);

    // Resume + sync manuale durante la PUT: stessa modifica.
    settings.flushRemotePush();
    settings.flushRemotePush();
    api.putGate!.complete();
    await waitUntil(() async => !settings.hasPendingRemotePush);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(api.settingsPuts, 1, reason: 'niente PUT duplicata');

    api.blockPutCall = 2;
    await settings.setThemeMode(ThemeMode.light);
    settings.flushRemotePush();
    await waitUntil(() async => api.settingsPuts == 2 && api.putGate != null);
    await settings.setThemeMode(ThemeMode.system);
    settings.flushRemotePush();
    api.putGate!.complete();
    await waitUntil(() async => api.settingsPuts == 3);
    await waitUntil(() async => !settings.hasPendingRemotePush);
    expect(api.settingsPutBodies.last, contains('"theme":"system"'));
  });

  test('URL salvato invalido backend: sync/check/reset senza prompt, '
      'motivo invalidUrl', () async {
    final (container, notifier) = await seedBackend(
      'http://192.168.1.10:8080?x=1',
    );
    lan.denied = false;
    api.healthCalls = 0;

    expect(await notifier.triggerSync(), isFalse);
    expect(lan.interactiveCalls, isEmpty);
    expect(api.requests, isEmpty);
    expect(
      container.read(syncProvider).lastSyncMessageReason,
      SyncMessageReason.invalidUrl,
    );

    expect(await notifier.checkConnection(manual: true), isFalse);
    expect(lan.interactiveCalls, isEmpty);
    expect(api.healthCalls, 0);
    expect(
      container.read(syncProvider).lastSyncMessageReason,
      SyncMessageReason.invalidUrl,
    );

    expect(await notifier.resetOrdering(), isFalse);
    expect(lan.interactiveCalls, isEmpty);
    expect(api.requests, isEmpty);
    expect(
      container.read(syncProvider).lastSyncMessageReason,
      SyncMessageReason.invalidUrl,
    );
  });

  test('URL salvato invalido WebDAV: check/sync senza prompt, '
      'motivo invalidUrl', () async {
    lan.denied = false;
    final (container, notifier) = await seedWebDav(
      'https://cloud.example.com/remote.php/dav/files/user/Scripta',
    );
    // Bundle corrotto dopo l'avvio (legacy/manomissione storage).
    storage.webdav = const StoredWebDavCredentials(
      url: 'http://192.168.1.10/remote.php/dav/files/user/Scripta?x=1',
      username: 'user',
      appPassword: 'app-password',
      folder: 'Scripta',
    );

    expect(await notifier.checkConnection(manual: true), isFalse);
    expect(lan.interactiveCalls, isEmpty);
    expect(server.requests, isEmpty);
    var state = container.read(syncProvider);
    expect(state.lastSyncMessageReason, SyncMessageReason.invalidUrl);
    expect(state.webdavErrorKind, WebDavErrorKind.invalidConfig);

    expect(await notifier.triggerSync(), isFalse);
    expect(lan.interactiveCalls, isEmpty);
    expect(server.requests, isEmpty);
    state = container.read(syncProvider);
    expect(state.lastSyncMessageReason, SyncMessageReason.invalidUrl);
  });

  test('automatico accodato dietro giro fallito: una transizione '
      'successiva non lo serve', () async {
    final (container, notifier) = await seedBackend('https://sync.example.com');
    api.blockFirstSync = Completer<void>();
    final first = notifier.triggerSync(manual: false);
    await waitUntil(() async => api.syncCalls == 1);
    expect(await notifier.triggerSync(manual: false), isFalse);

    api.blockFirstSync!.complete();
    expect(await first, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(api.syncCalls, 1);

    // Transizione che si chiude col drain (login fallito, sessione
    // precedente intatta): l'automatico stale non deve partire.
    api.loginStatus = 401;
    expect(
      await notifier.login(
        serverUrl: 'https://sync.example.com',
        username: 'mario',
        password: 'wrong',
      ),
      isFalse,
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(api.syncCalls, 1, reason: 'automatico stale non servito');
    expect(container.read(syncProvider).isAuthenticated, isTrue);
  });

  test('allegati espliciti con caps ignote: prompt LAN consentito', () async {
    final (container, _) = await seedBackend('http://192.168.1.10:8080');
    await AttachmentsDao().insert(
      AttachmentRow(
        id: 'd',
        name: 'd.pdf',
        folderId: null,
        kind: 'pdf',
        mime: 'application/pdf',
        sizeBytes: 10,
        sha256: 'a' * 64,
        isFavorite: false,
        isPinned: false,
        createdAt: 1,
        updatedAt: 1,
        deletedAt: null,
        uploadState: 0,
      ),
    );
    final service = container.read(attachmentTransferServiceProvider);
    await service.enqueueDownload('d', userInitiated: true);
    expect(lan.interactiveCalls, [true], reason: 'prompt esplicito');
    expect(api.requests, isEmpty, reason: 'gate negato: zero rete');
    expect(service.progress.value['d']?.error, TransferError.network);
  });

  test('settings: modifica in debounce durante PUT, PUT sent prima del '
      'debounce, il nuovo payload parte comunque', () async {
    final (container, _) = await seedBackend('https://sync.example.com');
    final settings = container.read(settingsProvider.notifier);
    api.blockPutCall = 1;
    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await waitUntil(() async => api.settingsPuts == 1 && api.putGate != null);

    // Modifica durante la PUT SENZA flush esplicito: resta in
    // debounce (400 ms), payload non ancora accodato. La PUT finisce
    // prima del debounce: il suo sent non deve azzerare il pending
    // della modifica più recente.
    await settings.setThemeMode(ThemeMode.light);
    api.putGate!.complete();

    await waitUntil(() async => api.settingsPuts == 2);
    await waitUntil(() async => !settings.hasPendingRemotePush);
    expect(api.settingsPutBodies.last, contains('"theme":"light"'));
  });

  test('settings unsupported: modifica in debounce durante l\'invio '
      'non viene persa', () async {
    final gateway = FakeSettingsGateway()..firstPushGate = Completer<void>();
    final registry = SyncSettingsGatewayRegistry()..register(gateway);
    final container = ProviderContainer(
      overrides: [syncSettingsGatewayProvider.overrideWithValue(registry)],
    );
    addTearDown(container.dispose);
    final settings = container.read(settingsProvider.notifier);

    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await waitUntil(() async => gateway.pushes.length == 1);

    await settings.setThemeMode(ThemeMode.light);
    gateway.firstPushGate!.complete();

    await waitUntil(() async => gateway.pushes.length == 2);
    await waitUntil(() async => !settings.hasPendingRemotePush);
    expect(gateway.pushes.last.theme, 'light');
  });

  test('login distruttivo fallito: payload della vecchia identità '
      'scartato, non parte sul login successivo', () async {
    final (container, notifier) = await seedBackend(
      'http://192.168.1.10:8080',
      username: 'A',
      userId: 'uid-A',
      token: 'token-A',
    );
    final settings = container.read(settingsProvider.notifier);
    // Payload di A deferred (gate LAN negato).
    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(settings.hasPendingRemotePush, isTrue);
    expect(api.settingsPuts, 0);

    // Switch A -> B: wipe avvenuto, salvataggio sessione fallisce.
    lan.denied = false;
    storage.failSaveSession = true;
    expect(
      await notifier.login(
        serverUrl: 'https://sync.example.com',
        username: 'B',
        password: 'secret',
        confirmAccountSwitch: (_) async => true,
      ),
      isFalse,
    );
    expect(container.read(syncProvider).isAuthenticated, isFalse);
    expect(
      settings.hasPendingRemotePush,
      isFalse,
      reason: 'payload di A scartato alla chiusura distruttiva',
    );

    // Login successivo su B (wasAuthenticated false): niente PUT di A.
    storage.failSaveSession = false;
    expect(
      await notifier.login(
        serverUrl: 'https://sync.example.com',
        username: 'B',
        password: 'secret',
        confirmAccountSwitch: (_) async => true,
      ),
      isTrue,
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(api.settingsPuts, 0, reason: 'payload di A mai inviato a B');
    expect(container.read(syncProvider).username, 'B');
  });

  test('settings deferred: re-login stessa identità lo conserva e '
      'lo invia', () async {
    final (container, notifier) = await seedBackend(
      'http://192.168.1.10:8080',
      username: 'A',
      userId: 'uid-A',
      token: 'token-A',
    );
    final settings = container.read(settingsProvider.notifier);
    // Caricamento iniziale settings assestato, altrimenti la sua
    // lettura prefs sovrascrive la modifica appena fatta.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await settings.setThemeMode(ThemeMode.dark);
    settings.flushRemotePush();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(settings.hasPendingRemotePush, isTrue);
    expect(api.settingsPuts, 0);

    lan.denied = false;
    expect(
      await notifier.login(
        serverUrl: 'http://192.168.1.10:8080',
        username: 'A',
        password: 'secret',
      ),
      isTrue,
    );
    await waitUntil(() async => api.settingsPuts == 1);
    await waitUntil(() async => !settings.hasPendingRemotePush);
    expect(api.settingsPutAuth, ['Bearer token-A']);
    expect(api.settingsPutBodies.single, contains('"theme":"dark"'));
  });

  test('resetOrdering: switch durante il gate verso altro account '
      'stesso server, zero mutazione remota su B', () async {
    final (container, notifier) = await seedBackend(
      'http://192.168.1.10:8080',
      username: 'A',
      userId: 'uid-A',
      token: 'token-A',
    );
    lan.denied = false;
    final gateBlock = Completer<void>();
    lan.gateBlock = gateBlock;
    final reset = notifier.resetOrdering();
    await waitUntil(() async => lan.interactiveCalls.length == 1);

    // Switch A -> B sullo stesso server mentre il prompt è aperto:
    // il gate del login non è bloccato (one-shot).
    expect(
      await notifier.login(
        serverUrl: 'http://192.168.1.10:8080',
        username: 'B',
        password: 'secret',
        confirmAccountSwitch: (_) async => true,
      ),
      isTrue,
    );
    gateBlock.complete();

    expect(await reset, isFalse);
    expect(
      api.requests.where((r) => r.contains('/api/v1/ordering/reset')),
      isEmpty,
      reason: 'nessun reset remoto come B',
    );
    expect(container.read(syncProvider).username, 'B');
  });

  test('sync WebDAV: switch durante la lettura credenziali, niente '
      'prompt stale per la vecchia identità', () async {
    lan.denied = false;
    final (container, notifier) = await seedWebDav(
      'http://192.168.1.10/remote.php/dav/files/user/Scripta',
    );
    final readBlock = Completer<void>();
    storage.blockNextWebDavRead = readBlock;
    final round = notifier.triggerSync();
    await waitUntil(() async => storage.webDavReadBlocked);

    expect(
      await notifier.login(
        serverUrl: 'https://sync.example.com',
        username: 'B',
        password: 'secret',
        confirmAccountSwitch: (_) async => true,
      ),
      isTrue,
    );
    lan.interactiveCalls.clear();
    readBlock.complete();

    expect(await round, isFalse);
    expect(
      lan.interactiveCalls,
      isEmpty,
      reason: 'nessun prompt per l\'URL WebDAV della vecchia identità',
    );
    expect(server.requests, isEmpty);
    expect(container.read(syncProvider).username, 'B');
    // Il primo giro di B, accodato dietro il round stale, viene
    // servito a round finito: lascialo assestare prima del dispose.
    await waitUntil(() async => api.syncCalls == 1);
    await Future<void>.delayed(const Duration(milliseconds: 150));
  });

  test('allegati espliciti con caps note-assenti: niente prompt LAN '
      'in più', () async {
    final (container, notifier) = await seedBackend('http://192.168.1.10:8080');
    // Sync riuscita su server vecchio senza caps: ora sono
    // note-assenti, non ignote.
    lan.denied = false;
    api.syncCaps = false;
    expect(await notifier.triggerSync(), isTrue);
    expect(notifier.serverCaps, isNull);
    lan.interactiveCalls.clear();
    api.requests.clear();

    await AttachmentsDao().insert(
      AttachmentRow(
        id: 'd',
        name: 'd.pdf',
        folderId: null,
        kind: 'pdf',
        mime: 'application/pdf',
        sizeBytes: 10,
        sha256: 'a' * 64,
        isFavorite: false,
        isPinned: false,
        createdAt: 1,
        updatedAt: 1,
        deletedAt: null,
        uploadState: 0,
      ),
    );
    lan.denied = true;
    final service = container.read(attachmentTransferServiceProvider);
    await service.enqueueDownload('d', userInitiated: true);
    expect(
      lan.interactiveCalls,
      isEmpty,
      reason: 'caps note-assenti: nessun prompt esplicito',
    );
    expect(api.requests, isEmpty);
    expect(service.progress.value['d']?.error, TransferError.network);
  });

  test('automatico rimasto dopo follow-up esauriti: una transizione '
      'successiva non lo serve', () async {
    final (container, notifier) = await seedBackend('https://sync.example.com');
    api.blockSyncs = true;
    final first = notifier.triggerSync(manual: false);
    // Giro iniziale + 2 follow-up, ognuno con un automatico accodato
    // durante il giro: dopo il terzo i follow-up sono esauriti e
    // l'ultimo automatico resta in mano al finally.
    for (var call = 1; call <= 3; call++) {
      await waitUntil(() async => api.syncCalls == call);
      expect(await notifier.triggerSync(manual: false), isFalse);
      api.syncGates[call - 1].complete();
    }
    expect(await first, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(api.syncCalls, 3);

    api.blockSyncs = false;
    api.loginStatus = 401;
    expect(
      await notifier.login(
        serverUrl: 'https://sync.example.com',
        username: 'mario',
        password: 'wrong',
      ),
      isFalse,
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(api.syncCalls, 3, reason: 'automatico stale non servito');
    expect(container.read(syncProvider).isAuthenticated, isTrue);
  });
}
