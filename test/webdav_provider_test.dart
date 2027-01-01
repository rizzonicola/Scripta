import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/database/sync_meta_dao.dart';
import 'package:scripta/core/services/secure_storage_provider.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:scripta/features/attachments/providers/attachment_services_provider.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/sync/models/sync_config.dart';
import 'package:scripta/features/sync/providers/sync_provider.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';
import 'package:scripta/features/sync/webdav/webdav_errors.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_webdav_server.dart';

const baseSegments = ['remote.php', 'dav', 'files', 'user', 'Scripta'];

class MockStorage extends SecureStorageService {
  MockStorage() : super(null);
  final Map<String, String> memory = {};
  StoredWebDavCredentials? webdav;
  bool memoryOnly = false;
  bool getSessionThrows = false;
  Completer<void>? clearGate;

  @override
  bool get isWebDavCredentialsMemoryOnly => memoryOnly;

  @override
  Future<bool> probeWebDavCredentialsMemoryOnly() async => memoryOnly;

  @override
  Future<void> saveSession(StoredSession session) async {
    memory['token'] = session.token;
    memory['refresh'] = session.refreshToken;
    memory['url'] = session.serverUrl;
    memory['user'] = session.username;
    memory['uid'] = session.userId;
  }

  @override
  Future<StoredSession?> getSession() async {
    if (getSessionThrows) throw StateError('keystore illeggibile');
    final token = memory['token'];
    final url = memory['url'];
    final uid = memory['uid'];
    if (token == null || url == null || uid == null) return null;
    return StoredSession(
      token: token,
      refreshToken: memory['refresh'] ?? '',
      serverUrl: url,
      username: memory['user'] ?? '',
      userId: uid,
    );
  }

  @override
  Future<String?> getServerUrl() async => memory['url'];
  @override
  Future<String?> getUsername() async => memory['user'];

  @override
  Future<void> clearAuth({bool includeWebDav = true}) async {
    memory.clear();
    if (includeWebDav) webdav = null;
  }

  @override
  Future<void> saveWebDavCredentials(StoredWebDavCredentials c) async =>
      webdav = c;
  @override
  Future<StoredWebDavCredentials?> getWebDavCredentials() async => webdav;
  @override
  Future<void> clearWebDavCredentials() async {
    if (clearGate != null) await clearGate!.future;
    webdav = null;
  }
}

NoteRow note(int id, String content) => NoteRow(
  id: '00000000-0000-4000-8000-${id.toString().padLeft(12, '0')}',
  title: 'Nota $id',
  content: content,
  folderId: null,
  isFavorite: false,
  isPinned: false,
  orderIndex: 0,
  createdAt: 1000,
  updatedAt: 2000,
  deletedAt: null,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late FakeWebDavServer server;
  late MockStorage storage;
  http.Client Function()? clientFactoryOverride;

  ProviderContainer makeContainer() {
    final api = SyncApiService(
      MockClient((_) async => http.Response('{"ok":true}', 200)),
    );
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(storage),
        syncApiServiceProvider.overrideWithValue(api),
        attachmentStoreProvider.overrideWithValue(
          AttachmentStore(
            rootProvider: () async => Directory(p.join(tmp.path, 'store')),
          ),
        ),
        syncProvider.overrideWith(
          (ref) => SyncNotifier(
            ref,
            api,
            storage,
            webDavHttpClientFactory: () =>
                clientFactoryOverride?.call() ?? server.client,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    tmp = await Directory.systemTemp.createTemp('scripta_webdav_provider_');
    AppDatabase.debugDatabasePathOverride = p.join(tmp.path, 'test.db');
    server = FakeWebDavServer(
      quotaUsedBytes: 100,
      quotaAvailableBytes: 1000000,
    );
    server.seedCollection(['remote.php', 'dav', 'files', 'user']);
    storage = MockStorage();
    clientFactoryOverride = null;
  });

  tearDown(() async {
    // Lascia finire il pump allegati in background del giro.
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('preview discovery Nextcloud e connect con conferma', () async {
    await NotesDao().upsert(note(2, 'locale'));
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;

    final preview = await notifier.previewWebDavConnection(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
    );
    expect(preview.host, 'cloud.example.com');
    expect(preview.folder, 'Scripta');
    expect(preview.isLanHttp, isFalse);
    expect(preview.localNoteCount, 1);
    expect(preview.remoteNoteCount, 0);
    expect(preview.remoteEmpty, isTrue);
    expect(storage.webdav, isNull); // preview in sola lettura

    var confirmed = false;
    final ok = await notifier.connectWebDav(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
      confirmPreview: (p) async {
        confirmed = true;
        return true;
      },
    );
    expect(ok, isTrue);
    expect(confirmed, isTrue);
    final state = container.read(syncProvider);
    expect(state.isWebDav, isTrue);
    expect(state.isAuthenticated, isTrue);
    expect(state.webdavHost, 'cloud.example.com');
    expect(state.webdavFolder, 'Scripta');
    expect(state.quotaKnown, isTrue);
    expect(storage.webdav, isNotNull);
    expect(server.exists([...baseSegments, 'manifest.json']), isTrue);
    expect(await SyncMetaDao().getMetaValue('transport:v1:selected'), 'webdav');

    await notifier.disconnectWebDav();
    expect(storage.webdav, isNull);
    expect(container.read(syncProvider).isAuthenticated, isFalse);
    expect((await NotesDao().getActive()).single.content, 'locale');
  });

  test('entrambi popolati senza conferma: abort, dati intatti', () async {
    await NotesDao().upsert(note(2, 'prima'));
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    expect(
      await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => true,
      ),
      isTrue,
    );
    await notifier.disconnectWebDav();
    await NotesDao().upsert(note(3, 'seconda locale'));

    final refused = await notifier.connectWebDav(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
    );
    expect(refused, isFalse);
    expect(storage.webdav, isNull);
    expect(await NotesDao().getActive(), hasLength(2));

    final accepted = await notifier.connectWebDav(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
      confirmPreview: (_) async => true,
    );
    expect(accepted, isTrue);
    expect(await NotesDao().getActive(), hasLength(2));
  });

  test('identità diversa: conferma account switch e wipe attivi', () async {
    await NotesDao().upsert(note(2, 'vecchio account'));
    await SyncMetaDao().setAccountIdentity('backend:https://old.example.com');
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;

    final preview = await notifier.previewWebDavConnection(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
    );
    expect(preview.requiresAccountSwitchWipe, isTrue);

    final refused = await notifier.connectWebDav(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
      confirmPreview: (_) async => true,
    );
    expect(refused, isFalse);
    expect(await NotesDao().getActive(), hasLength(1));

    final accepted = await notifier.connectWebDav(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
      confirmPreview: (_) async => true,
      confirmAccountSwitch: (_) async => true,
    );
    expect(accepted, isTrue);
    expect(await NotesDao().getActive(), isEmpty);

    // Tombstone conservato attraverso il wipe: nota presente nel vault,
    // cancellata localmente sotto altra identità, il reconnect con
    // switch deve propagare la cancellazione, non resuscitarla.
    await NotesDao().upsert(note(4, 'da cancellare'));
    await notifier.triggerSync();
    expect(await NotesDao().getActive(), hasLength(1));
    await notifier.disconnectWebDav();
    final row = (await NotesDao().getActive()).single;
    await NotesDao().upsert(
      NoteRow(
        id: row.id,
        title: row.title,
        content: row.content,
        folderId: null,
        isFavorite: false,
        isPinned: false,
        orderIndex: 0,
        createdAt: row.createdAt,
        updatedAt: row.updatedAt + 100000,
        deletedAt: row.updatedAt + 100000,
      ),
    );
    await SyncMetaDao().setAccountIdentity('backend:https://other.example.com');
    final switched = await notifier.connectWebDav(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
      confirmPreview: (_) async => true,
      confirmAccountSwitch: (_) async => true,
    );
    expect(switched, isTrue);
    // L'originale è tombstone nel manifest; la versione remota attiva è
    // preservata come copia conflitto (delete-vs-edit senza base).
    final active = await NotesDao().getActive();
    expect(active.single.id, isNot(row.id));
    expect(active.single.title, contains('conflitto'));
    final manifest = String.fromCharCodes(
      server.fileBytes([...baseSegments, 'manifest.json'])!,
    );
    expect(manifest, contains(row.id));
    expect(manifest, contains('deleted_at'));
  });

  test(
    '401 in preview: errore tipizzato, nessuna credenziale salvata',
    () async {
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      await expectLater(
        notifier.previewWebDavConnection(
          url: 'https://cloud.example.com',
          username: 'user',
          password: 'password-sbagliata',
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.authentication,
          ),
        ),
      );
      expect(storage.webdav, isNull);
    },
  );

  test('preview HTTP LAN segnalata', () async {
    server.seedCollection(baseSegments);
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    final preview = await notifier.previewWebDavConnection(
      url: 'http://192.168.1.10/remote.php/dav/files/user',
      username: 'user',
      password: 'app-password',
    );
    expect(preview.isLanHttp, isTrue);
    expect(preview.host, '192.168.1.10');
  });

  test('startup: entrambi i bundle, vince il trasporto persistito', () async {
    server.seedCollection(baseSegments);
    await storage.saveSession(
      const StoredSession(
        token: 'tok',
        refreshToken: 'ref',
        serverUrl: 'https://backend.example.com',
        username: 'nicola',
        userId: 'uid-1',
      ),
    );
    storage.webdav = const StoredWebDavCredentials(
      url: 'https://cloud.example.com/remote.php/dav/files/user/Scripta',
      username: 'user',
      appPassword: 'app-password',
      folder: 'Scripta',
    );
    await SyncMetaDao().setMetaValue('transport:v1:selected', 'webdav');

    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    var state = container.read(syncProvider);
    expect(state.isWebDav, isTrue);
    expect(state.isAuthenticated, isTrue);
    expect(state.webdavFolder, 'Scripta');
    expect(state.serverUrl, isEmpty);
    container.dispose();

    // Secondo scenario legacy separato: senza identità registrata il
    // bundle backend è quello attivo, WebDAV inattivo mai usato.
    await (await AppDatabase.instance.db).delete(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['account_identity'],
    );
    await SyncMetaDao().setMetaValue('transport:v1:selected', 'backend');
    final container2 = makeContainer();
    final notifier2 = container2.read(syncProvider.notifier);
    await notifier2.initialized;
    state = container2.read(syncProvider);
    expect(state.isWebDav, isFalse);
    expect(state.isAuthenticated, isTrue);
    expect(state.username, 'nicola');
    expect(state.webdavFolder, isNull);
  });

  test(
    'startup: identità registrata diversa dal bundle WebDAV: scollegato',
    () async {
      server.seedCollection(baseSegments);
      storage.webdav = const StoredWebDavCredentials(
        url: 'https://cloud.example.com/remote.php/dav/files/user/Scripta',
        username: 'user',
        appPassword: 'app-password',
        folder: 'Scripta',
      );
      await SyncMetaDao().setMetaValue('transport:v1:selected', 'webdav');
      await SyncMetaDao().setAccountIdentity(
        'webdav:https://other.example.com/dav|other|Scripta',
      );
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final state = container.read(syncProvider);
      expect(state.isWebDav, isTrue);
      expect(state.isAuthenticated, isFalse);
      expect(
        state.webdavConnectError,
        WebDavConnectError.accountSwitchConfirmationRequired,
      );
      expect(state.lastError, isNull);
      expect(server.requests, isEmpty);
    },
  );

  test('auth-blocked: automatici fermi, manuale ritenta una volta', () async {
    server.seedCollection(baseSegments);
    storage.webdav = const StoredWebDavCredentials(
      url: 'https://cloud.example.com/remote.php/dav/files/user/Scripta',
      username: 'user',
      appPassword: 'app-password',
      folder: 'Scripta',
    );
    await SyncMetaDao().setMetaValue('transport:v1:selected', 'webdav');
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    await Future<void>.delayed(const Duration(milliseconds: 100));

    server.intercept = (_) => http.Response('', 401);
    expect(await notifier.triggerSync(), isFalse);
    final state = container.read(syncProvider);
    expect(state.webdavErrorKind, WebDavErrorKind.authentication);
    expect(state.lastError, isNull);
    expect(state.lastSyncMessage, isNull);

    server.requests.clear();
    expect(await notifier.triggerSync(manual: false), isFalse);
    expect(await notifier.checkConnection(manual: false), isFalse);
    // onAppResumed è automatico: non deve sbloccare l'auth-blocked.
    notifier.onAppResumed();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(server.requests, isEmpty);
    expect(state.lastSyncMessageReason, SyncMessageReason.auth);

    expect(await notifier.triggerSync(), isFalse);
    expect(server.requests, isNotEmpty);
    server.requests.clear();
    expect(await notifier.triggerSync(manual: false), isFalse);
    expect(server.requests, isEmpty);
  });

  test('transizione disconnect: trigger automatico non parte con vecchie credenziali', () async {
    await NotesDao().upsert(note(2, 'locale'));
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    expect(
      await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => true,
      ),
      isTrue,
    );
    server.requests.clear();
    storage.clearGate = Completer<void>();
    final disconnecting = notifier.disconnectWebDav();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    // Finestra di switch: isSyncing è false e le credenziali sono
    // ancora quelle vecchie, ma la generazione è già nuova.
    expect(await notifier.triggerSync(manual: false), isFalse);
    expect(await notifier.checkConnection(manual: false), isFalse);
    expect(server.requests, isEmpty);
    storage.clearGate!.complete();
    await disconnecting;
    expect(container.read(syncProvider).isAuthenticated, isFalse);
    expect(server.requests, isEmpty);
  });

  test(
    'transizione connect: trigger in dialog accodato e servito dopo abort',
    () async {
      await NotesDao().upsert(note(2, 'locale'));
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(
        await notifier.connectWebDav(
          url: 'https://cloud.example.com',
          username: 'user',
          password: 'app-password',
          confirmPreview: (_) async => true,
        ),
        isTrue,
      );
      var requestsDuringDialog = -1;
      final refused = await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async {
          server.requests.clear();
          expect(await notifier.triggerSync(manual: false), isFalse);
          requestsDuringDialog = server.requests.length;
          return false;
        },
      );
      expect(refused, isFalse);
      expect(requestsDuringDialog, 0);
      expect(
        container.read(syncProvider).lastSyncMessageReason,
        SyncMessageReason.cancelled,
      );
      // Il trigger accodato viene servito a transizione chiusa.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(server.requests, isNotEmpty);
    },
  );

  test('preview primo connect: memory-only da stato storage', () async {
    storage.memoryOnly = true;
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    final preview = await notifier.previewWebDavConnection(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
    );
    expect(preview.memoryOnlyCredentials, isTrue);
  });

  test(
    'cartella effettiva invalida: stop pre-dialog, niente wipe/save',
    () async {
      await NotesDao().upsert(note(2, 'locale'));
      server.seedCollection(['remote.php', 'dav', 'files', 'user', 'Scripta.']);
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      var confirmCalled = false;
      final ok = await notifier.connectWebDav(
        url: 'https://cloud.example.com/remote.php/dav/files/user/Scripta.',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async {
          confirmCalled = true;
          return true;
        },
      );
      expect(ok, isFalse);
      expect(confirmCalled, isFalse);
      expect(storage.webdav, isNull);
      expect(await NotesDao().getActive(), hasLength(1));
      expect(
        container.read(syncProvider).webdavErrorKind,
        WebDavErrorKind.invalidConfig,
      );
    },
  );

  test(
    'logout/logoutAll con getSession che lancia: transizione chiusa, sync viva',
    () async {
      await NotesDao().upsert(note(2, 'locale'));
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      Future<bool> connect() => notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => true,
      );
      expect(await connect(), isTrue);

      storage.getSessionThrows = true;
      await notifier.logout();
      expect(container.read(syncProvider).isAuthenticated, isFalse);
      storage.getSessionThrows = false;
      // Transizione non trapelata: ricollegamento e giro funzionano.
      expect(await connect(), isTrue);
      expect(await notifier.triggerSync(), isTrue);

      storage.getSessionThrows = true;
      expect(await notifier.logoutAllDevices(), isFalse);
      expect(container.read(syncProvider).isAuthenticated, isFalse);
      storage.getSessionThrows = false;
      expect(await connect(), isTrue);
      expect(await notifier.triggerSync(), isTrue);
    },
  );

  test('validazione target prima del probe: niente rete', () async {
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    // Username nel path DAV diverso dal campo.
    final ok = await notifier.connectWebDav(
      url: 'https://cloud.example.com/remote.php/dav/files/altro/Scripta',
      username: 'user',
      password: 'app-password',
      confirmPreview: (_) async => true,
    );
    expect(ok, isFalse);
    expect(
      container.read(syncProvider).webdavErrorKind,
      WebDavErrorKind.invalidConfig,
    );
    expect(server.requests, isEmpty);
    // Cartella effettiva invalida e username invalido in preview.
    await expectLater(
      notifier.previewWebDavConnection(
        url: 'https://cloud.example.com/remote.php/dav/files/user/Scripta.',
        username: 'user',
        password: 'app-password',
      ),
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.invalidConfig,
        ),
      ),
    );
    await expectLater(
      notifier.previewWebDavConnection(
        url: 'https://cloud.example.com',
        username: 'a/b',
        password: 'app-password',
      ),
      throwsA(isA<WebDavException>()),
    );
    expect(server.requests, isEmpty);
  });

  test('quota persistita coerente a connect e disconnect', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('scripta_quota_exceeded', true);
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    expect(
      await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => true,
      ),
      isTrue,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(prefs.getBool('scripta_quota_exceeded'), isFalse);
    expect(container.read(syncProvider).quotaExceeded, isFalse);

    await prefs.setBool('scripta_quota_exceeded', true);
    await notifier.disconnectWebDav();
    expect(prefs.getBool('scripta_quota_exceeded'), isFalse);
  });

  test(
    'trigger manuale accodato in transizione servito come manuale',
    () async {
      await NotesDao().upsert(note(2, 'locale'));
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(
        await notifier.connectWebDav(
          url: 'https://cloud.example.com',
          username: 'user',
          password: 'app-password',
          confirmPreview: (_) async => true,
        ),
        isTrue,
      );
      // Auth-blocked: 401 sul giro manuale, poi gli automatici si fermano.
      server.intercept = (_) => http.Response('', 401);
      expect(await notifier.triggerSync(), isFalse);
      server.requests.clear();
      expect(await notifier.triggerSync(manual: false), isFalse);
      expect(server.requests, isEmpty);

      // Nuovo connect (probe ok), nel dialog un trigger MANUALE si
      // accoda; abort: il drain deve servirlo come manuale, cioè
      // sbloccare l'auth-blocked e tentare davvero (401 di nuovo).
      server.intercept = null;
      final refused = await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async {
          server.intercept = (_) => http.Response('', 401);
          server.requests.clear();
          expect(await notifier.triggerSync(), isFalse);
          return false;
        },
      );
      expect(refused, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        server.requests,
        isNotEmpty,
        reason: 'drain manuale: tentativo reale nonostante auth-blocked',
      );
      server.intercept = null;
    },
  );

  test('drain dopo abort non concorrente col giro stale in volo', () async {
    await NotesDao().upsert(note(2, 'locale'));
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    expect(
      await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => true,
      ),
      isTrue,
    );
    // Client gated: la prima GET manifest del giro stale si ferma.
    final gate = Completer<void>();
    final entered = Completer<void>();
    var armed = true;
    clientFactoryOverride = () => MockClient((request) async {
      if (armed &&
          request.method == 'GET' &&
          request.url.path.endsWith('/manifest.json')) {
        armed = false;
        entered.complete();
        await gate.future;
      }
      final forwarded = http.Request(request.method, request.url)
        ..headers.addAll(request.headers)
        ..bodyBytes = request.bodyBytes;
      final streamed = await server.client.send(forwarded);
      return http.Response.fromStream(streamed);
    });
    final stale = notifier.triggerSync(manual: false);
    await entered.future.timeout(const Duration(seconds: 5));

    // Connect abortito nel dialog con trigger accodato: il drain non
    // deve partire mentre il giro stale è ancora in volo.
    final refused = await notifier.connectWebDav(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
      confirmPreview: (_) async {
        expect(await notifier.triggerSync(), isFalse);
        return false;
      },
    );
    expect(refused, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final requestsWhileStale = server.requests.length;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      server.requests.length,
      requestsWhileStale,
      reason: 'nessun giro concorrente col stale',
    );

    gate.complete();
    // Il giro stale è cancellato dal cambio generazione del connect.
    expect(await stale.timeout(const Duration(seconds: 10)), isFalse);
    // L'accodato viene servito dopo il giro stale.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(server.requests.length, greaterThan(requestsWhileStale));
    expect(container.read(syncProvider).isAuthenticated, isTrue);
    clientFactoryOverride = null;
  });

  test('conferma massa: impronte, sottoinsieme ok, riga cambiata no', () {
    FullResyncConfirmation conf(Map<String, String> notes) =>
        FullResyncConfirmation(
          notesToDelete: notes.length,
          cleanNotes: 20,
          foldersToDelete: 0,
          cleanFolders: 0,
          attachmentsToDelete: 0,
          cleanAttachments: 0,
          noteDeletions: notes,
        );
    final accepted = conf({'a': 'h1', 'b': 'h2'});
    expect(accepted.coversDeletionsOf(conf({'a': 'h1'})), isTrue);
    expect(accepted.coversDeletionsOf(conf({'a': 'h1', 'b': 'hX'})), isFalse);
    expect(accepted.coversDeletionsOf(conf({'c': 'h1'})), isFalse);
  });
}
