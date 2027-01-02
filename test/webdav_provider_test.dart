import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/folders_dao.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/database/sync_meta_dao.dart';
import 'package:scripta/core/services/local_network_permission_service.dart';
import 'package:scripta/core/services/secure_storage_provider.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:scripta/features/attachments/providers/attachment_services_provider.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/sync/models/sync_config.dart';
import 'package:scripta/features/sync/providers/sync_provider.dart';
import 'package:scripta/features/sync/models/sync_models.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';
import 'package:scripta/features/sync/webdav/webdav_manifest.dart';
import 'package:scripta/features/sync/webdav/webdav_errors.dart';
import 'package:scripta/features/sync/webdav/webdav_state_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_webdav_server.dart';

const baseSegments = ['remote.php', 'dav', 'files', 'user', 'Scripta'];

class MockStorage extends SecureStorageService {
  MockStorage() : super(null);
  final Map<String, String> memory = {};
  StoredWebDavCredentials? webdav;
  bool memoryOnly = false;
  bool getSessionThrows = false;
  bool getWebDavThrows = false;
  bool clearWebDavThrows = false;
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
  Future<StoredWebDavCredentials?> getWebDavCredentials() async {
    if (getWebDavThrows) throw StateError('storage sicuro irraggiungibile');
    return webdav;
  }

  @override
  Future<void> clearWebDavCredentials() async {
    if (clearGate != null) await clearGate!.future;
    if (clearWebDavThrows) throw StateError('delete credenziali fallita');
    webdav = null;
  }
}

class DenyingLocalNetwork extends LocalNetworkPermissionService {
  final List<bool> interactiveCalls = [];
  bool deny = true;

  @override
  Future<LocalNetworkPermissionResult> ensureForUrl(
    String url, {
    required bool interactive,
    bool restrictHttpToLocalNetwork = true,
  }) async {
    interactiveCalls.add(interactive);
    return deny
        ? LocalNetworkPermissionResult.denied
        : LocalNetworkPermissionResult.granted;
  }
}

/// Gate LAN che si può armare dopo il connect: trattiene il reset
/// nella finestra tra riverifica e azzeramento.
class GatedLocalNetwork extends LocalNetworkPermissionService {
  bool armed = false;
  final Completer<void> entered = Completer<void>();
  final Completer<void> release = Completer<void>();

  @override
  Future<LocalNetworkPermissionResult> ensureForUrl(
    String url, {
    required bool interactive,
    bool restrictHttpToLocalNetwork = true,
  }) async {
    if (armed) {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    }
    return LocalNetworkPermissionResult.granted;
  }
}

class ThrowingFoldersDao extends FoldersDao {
  bool throwOnGetActive = false;

  @override
  Future<List<FolderRow>> getActive() async {
    if (throwOnGetActive) throw StateError('DAO cartelle illeggibile');
    return super.getActive();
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
  Future<http.Response> Function(http.Request request)? apiHandlerOverride;

  ProviderContainer makeContainer({
    FoldersDao? foldersDao,
    LocalNetworkPermissionService? localNetworkPermission,
  }) {
    final api = SyncApiService(
      MockClient(
        (request) async =>
            apiHandlerOverride?.call(request) ??
            http.Response('{"ok":true}', 200),
      ),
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
            foldersDao: foldersDao,
            localNetworkPermission: localNetworkPermission,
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
    apiHandlerOverride = null;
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
    expect(preview.isUnencryptedHttp, isFalse);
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

  test(
    'preview totali remoti attivi e soglia conferma oltre 256MiB',
    () async {
      String id(int n) =>
          '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';
      final sha = 'a' * 64;
      WebDavManifestNote manifestNote(int n, int size, {int? deletedAt}) =>
          WebDavManifestNote(
            note: NoteChangeDto(
              id: id(n),
              title: 'Nota $n',
              content: '',
              folderId: null,
              isFavorite: false,
              isPinned: false,
              orderIndex: 0,
              createdAt: 1000,
              updatedAt: 2000,
              deletedAt: deletedAt,
            ),
            contentUpdatedAt: 2000,
            sha256: deletedAt == null ? sha : '',
            size: size,
          );
      AttachmentChangeDto manifestAttachment(
        int n,
        int size, {
        int? deletedAt,
      }) => AttachmentChangeDto(
        id: id(n),
        name: 'doc$n.pdf',
        folderId: null,
        kind: 'pdf',
        mime: 'application/pdf',
        sizeBytes: size,
        sha256: deletedAt == null ? sha : '',
        isFavorite: false,
        isPinned: false,
        createdAt: 1000,
        updatedAt: 2000,
        deletedAt: deletedAt,
      );
      final manifest = WebDavManifest(
        vaultId: id(900),
        generation: 1,
        prevManifestSha256: null,
        generatedAt: 2000,
        notes: [
          manifestNote(2, 100),
          manifestNote(3, 200),
          manifestNote(4, 999, deletedAt: 3000),
        ],
        attachments: [
          manifestAttachment(7, 300 * 1024 * 1024),
          manifestAttachment(8, 12345, deletedAt: 3000),
        ],
      );
      server.seedCollection(baseSegments);
      server.seedFile([...baseSegments, 'manifest.json'], manifest.encode());
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      final preview = await notifier.previewWebDavConnection(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
      );
      // Solo attivi: tombstone esclusi da conteggi e byte.
      expect(preview.remoteNoteCount, 2);
      expect(preview.remoteNoteBytes, 300);
      expect(preview.remoteAttachmentCount, 1);
      expect(preview.remoteAttachmentBytes, 300 * 1024 * 1024);
      expect(preview.remoteTotalBytes, 300 * 1024 * 1024 + 300);
      // Oltre soglia 256MiB: conferma obbligatoria.
      expect(preview.requiresConfirmation, isTrue);
    },
  );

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

    // Tombstone NON reinseriti a cambio identità: nota presente nel
    // vault, cancellata localmente sotto altra identità (dirty), più
    // un tombstone pulito mai esistito sul vault. Il reconnect con
    // switch non deve propagare nessuna cancellazione sulla nuova
    // identità: la nota remota attiva torna come sé stessa.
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
    // Tombstone pulito (già confermato in passato, mai sul vault).
    final cleanTombstone = note(5, 'mai sul vault');
    await NotesDao().upsertCleanBatch([
      NoteRow(
        id: cleanTombstone.id,
        title: cleanTombstone.title,
        content: cleanTombstone.content,
        folderId: null,
        isFavorite: false,
        isPinned: false,
        orderIndex: 0,
        createdAt: cleanTombstone.createdAt,
        updatedAt: cleanTombstone.updatedAt,
        deletedAt: cleanTombstone.updatedAt,
      ),
    ]);
    await SyncMetaDao().setAccountIdentity('backend:https://other.example.com');
    AccountSwitchWipeInfo? wipeInfo;
    final switched = await notifier.connectWebDav(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
      confirmPreview: (_) async => true,
      confirmAccountSwitch: (info) async {
        wipeInfo = info;
        return true;
      },
    );
    expect(switched, isTrue);
    // Dialog coerente: nessuna attiva da eliminare, la cancellazione
    // dirty conta tra le modifiche non sincronizzate perse.
    expect(wipeInfo, isNotNull);
    expect(wipeInfo!.notes, 0);
    expect(wipeInfo!.unsynced, greaterThanOrEqualTo(1));
    // Nulla propagato: la nota remota è attiva con lo stesso id,
    // nessun tombstone locale residuo, manifest senza deleted_at.
    final active = await NotesDao().getActive();
    expect(active.single.id, row.id);
    expect(active.single.content, 'da cancellare');
    final all = await NotesDao().getAllIncludingDeleted();
    expect(all.where((r) => r.deletedAt != null), isEmpty);
    final manifest = String.fromCharCodes(
      server.fileBytes([...baseSegments, 'manifest.json'])!,
    );
    expect(manifest, contains(row.id));
    expect(manifest, contains('"deleted_at":null'));
    expect(manifest, isNot(contains(RegExp(r'"deleted_at":[0-9]'))));
    expect(manifest, isNot(contains(cleanTombstone.id)));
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
    expect(preview.isUnencryptedHttp, isTrue);
    expect(preview.host, '192.168.1.10');
  });

  test('preview LAN con permesso negato: chiede interattivo, errore tipizzato, nessun probe', () async {
    server.seedCollection(baseSegments);
    final lan = DenyingLocalNetwork();
    final container = makeContainer(localNetworkPermission: lan);
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    final requestsBefore = server.requests.length;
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
    expect(lan.interactiveCalls, [true]);
    expect(server.requests.length, requestsBefore);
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
    'disconnect delete fallita: false, messaggio retry, watchdog, '
    'nessuna sync silenziosa, retry riesce',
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
      server.requests.clear();
      storage.clearWebDavThrows = true;
      expect(await notifier.disconnectWebDav(), isFalse);
      final state = container.read(syncProvider);
      // Sessione ancora attiva, credenziali ancora presenti.
      expect(state.isAuthenticated, isTrue);
      expect(state.isWebDav, isTrue);
      expect(state.isSyncing, isFalse);
      expect(storage.webdav, isNotNull);
      expect(state.lastSyncMessageKind, SyncMessageKind.error);
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.disconnectFailed,
      );
      // Watchdog riavviato, ma nessuna sync silenziosa post-fallimento.
      expect(notifier.hasConnectivityWatchdog, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(server.requests, isEmpty);
      // Retry: la delete ora riesce e disconnette davvero.
      storage.clearWebDavThrows = false;
      expect(await notifier.disconnectWebDav(), isTrue);
      expect(container.read(syncProvider).isAuthenticated, isFalse);
      expect(storage.webdav, isNull);
    },
  );

  test(
    'disconnect ramo non-WebDAV delete fallita: false e messaggio',
    () async {
      final container = makeContainer();
      final notifier = container.read(syncProvider.notifier);
      await notifier.initialized;
      expect(container.read(syncProvider).isWebDav, isFalse);
      storage.clearWebDavThrows = true;
      expect(await notifier.disconnectWebDav(), isFalse);
      final state = container.read(syncProvider);
      expect(state.lastSyncMessageKind, SyncMessageKind.error);
      expect(
        state.lastSyncMessageReason,
        SyncMessageReason.disconnectFailed,
      );
      storage.clearWebDavThrows = false;
      expect(await notifier.disconnectWebDav(), isTrue);
    },
  );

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
    // Legacy ownCloud: remote.php/webdav/<cartella invalida> (anche
    // con prefisso) è invalidConfig PRIMA del probe, zero richieste.
    for (final url in [
      'https://cloud.example.com/remote.php/webdav/Scripta.',
      'https://cloud.example.com/nextcloud/remote.php/webdav/Scripta.',
    ]) {
      await expectLater(
        notifier.previewWebDavConnection(
          url: url,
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
      expect(
        await notifier.connectWebDav(
          url: url,
          username: 'user',
          password: 'app-password',
          confirmPreview: (_) async => true,
        ),
        isFalse,
      );
      expect(
        container.read(syncProvider).webdavErrorKind,
        WebDavErrorKind.invalidConfig,
      );
    }
    expect(server.requests, isEmpty);
    expect(storage.webdav, isNull);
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
    'quota da trasferimento ignorata in transizione e dopo disconnect',
    () async {
      final prefs = await SharedPreferences.getInstance();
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

      // Sessione stabile: la callback di un upload quota accende
      // banner e flag persistito, come prima.
      notifier.markQuotaExceededFromTransfer();
      expect(container.read(syncProvider).quotaExceeded, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(prefs.getBool('scripta_quota_exceeded'), isTrue);

      await notifier.disconnectWebDav();
      expect(container.read(syncProvider).quotaExceeded, isFalse);
      expect(prefs.getBool('scripta_quota_exceeded'), isFalse);

      // Upload della sessione morta che fallisce quota DOPO il
      // disconnect: niente banner fantasma né flag riacceso.
      notifier.markQuotaExceededFromTransfer();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(container.read(syncProvider).quotaExceeded, isFalse);
      expect(
        container.read(syncProvider).lastSyncMessageReason,
        isNot(SyncMessageReason.quota),
      );
      expect(prefs.getBool('scripta_quota_exceeded'), isFalse);

      // Disconnect in volo: transizione attiva ma isAuthenticated
      // ancora vero. La stessa callback in questa finestra non deve
      // riaccendere nulla.
      expect(
        await notifier.connectWebDav(
          url: 'https://cloud.example.com',
          username: 'user',
          password: 'app-password',
          confirmPreview: (_) async => true,
        ),
        isTrue,
      );
      storage.clearGate = Completer<void>();
      final disconnecting = notifier.disconnectWebDav();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(container.read(syncProvider).isAuthenticated, isTrue);
      notifier.markQuotaExceededFromTransfer();
      expect(container.read(syncProvider).quotaExceeded, isFalse);
      storage.clearGate!.complete();
      await disconnecting;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(container.read(syncProvider).isAuthenticated, isFalse);
      expect(container.read(syncProvider).quotaExceeded, isFalse);
      expect(prefs.getBool('scripta_quota_exceeded'), isFalse);
    },
  );

  test('quota persistita azzerata a init disconnesso e con mismatch', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('scripta_quota_exceeded', true);
    var container = makeContainer();
    var notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    var state = container.read(syncProvider);
    expect(state.isAuthenticated, isFalse);
    expect(state.quotaExceeded, isFalse);
    expect(state.lastSyncMessageReason, isNot(SyncMessageReason.quota));
    expect(prefs.getBool('scripta_quota_exceeded'), isFalse);
    container.dispose();

    // Bundle WebDAV presente ma identità registrata diversa:
    // disconnesso per mismatch, niente avviso quota fantasma.
    await prefs.setBool('scripta_quota_exceeded', true);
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
    container = makeContainer();
    notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    state = container.read(syncProvider);
    expect(state.isAuthenticated, isFalse);
    expect(state.quotaExceeded, isFalse);
    expect(state.lastSyncMessageReason, isNot(SyncMessageReason.quota));
    expect(prefs.getBool('scripta_quota_exceeded'), isFalse);
    expect(server.requests, isEmpty);
  });

  test('quota azzerata da _endSession su 401 backend', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('scripta_sync_on_launch', false);
    await prefs.setBool('scripta_quota_exceeded', true);
    await storage.saveSession(
      const StoredSession(
        token: 'tok',
        refreshToken: 'ref',
        serverUrl: 'https://backend.example.com',
        username: 'nicola',
        userId: 'uid-1',
      ),
    );
    var unauthorized = false;
    apiHandlerOverride = (request) async =>
        unauthorized && !request.url.path.endsWith('/healthz')
        ? http.Response('{"error":"token scaduto"}', 401)
        : http.Response('{"ok":true}', 200);
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    // Sessione connessa: la quota persistita è ancora la sua.
    expect(container.read(syncProvider).isAuthenticated, isTrue);
    expect(container.read(syncProvider).quotaExceeded, isTrue);

    unauthorized = true;
    await notifier.fetchRemoteUserSettings();
    final state = container.read(syncProvider);
    expect(state.isAuthenticated, isFalse);
    expect(state.quotaExceeded, isFalse);
    expect(state.lastSyncMessageReason, SyncMessageReason.auth);
    expect(prefs.getBool('scripta_quota_exceeded'), isFalse);

    // Upload della sessione morta che fallisce quota DOPO endSession:
    // niente banner fantasma né flag persistito riacceso.
    notifier.markQuotaExceededFromTransfer();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(container.read(syncProvider).quotaExceeded, isFalse);
    expect(
      container.read(syncProvider).lastSyncMessageReason,
      SyncMessageReason.auth,
    );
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

  test(
    'manuale dietro giro + transizione sovrapposta: coda non persa',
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
      // Giro stale gated sul manifest.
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
          // Lo stale fallisce senza toccare il server: ogni richiesta
          // registrata dopo è del giro accodato servito, non sua.
          return http.Response('', 401);
        }
        final forwarded = http.Request(request.method, request.url)
          ..headers.addAll(request.headers)
          ..bodyBytes = request.bodyBytes;
        final streamed = await server.client.send(forwarded);
        return http.Response.fromStream(streamed);
      });
      final stale = notifier.triggerSync(manual: false);
      await entered.future.timeout(const Duration(seconds: 5));
      // Manuale accodato dietro il giro, PRIMA di ogni transizione.
      expect(await notifier.triggerSync(), isFalse);

      // Nuova transizione sovrapposta al giro e alla coda: abort nel
      // dialog senza nuovi trigger. La chiusura deve servire il
      // manuale accodato, non perderlo.
      final refused = await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => false,
      );
      expect(refused, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // Auth-blocked attivo prima che lo stale finisca: solo un

      // accodato servito come MANUALE può tentare dopo di lui.

      server.intercept = (_) => http.Response('', 401);

      expect(await notifier.checkConnection(manual: false), isFalse);

      final requestsWhileStale = server.requests.length;

      gate.complete();
      expect(await stale.timeout(const Duration(seconds: 10)), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        server.requests.length,
        greaterThan(requestsWhileStale),
        reason: 'manuale accodato servito dopo giro stale e abort',
      );
      expect(container.read(syncProvider).isAuthenticated, isTrue);

      server.intercept = null;

      // Flag puliti: un altro abort senza coda non fa partire giri
      // fantasma dopo la chiusura della transizione.
      expect(await notifier.triggerSync(), isTrue);
      final refusedAgain = await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => false,
      );
      expect(refusedAgain, isFalse);
      server.requests.clear();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(server.requests, isEmpty);
      clientFactoryOverride = null;
    },
  );

  test('drain dietro giro + seconda transizione: coda non persa', () async {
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
        // Lo stale fallisce senza toccare il server: ogni richiesta
        // registrata dopo è del giro accodato servito, non sua.
        return http.Response('', 401);
      }
      final forwarded = http.Request(request.method, request.url)
        ..headers.addAll(request.headers)
        ..bodyBytes = request.bodyBytes;
      final streamed = await server.client.send(forwarded);
      return http.Response.fromStream(streamed);
    });
    final stale = notifier.triggerSync(manual: false);
    await entered.future.timeout(const Duration(seconds: 5));

    // Primo abort: manuale in dialog, drain accodato dietro lo stale.
    expect(
      await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async {
          expect(await notifier.triggerSync(), isFalse);
          return false;
        },
      ),
      isFalse,
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    // Seconda transizione sovrapposta, nessun nuovo trigger: il
    // drain già accodato deve sopravvivere alla sua chiusura.
    expect(
      await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => false,
      ),
      isFalse,
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    // Auth-blocked attivo prima che lo stale finisca: solo un

    // accodato servito come MANUALE può tentare dopo di lui.

    server.intercept = (_) => http.Response('', 401);

    expect(await notifier.checkConnection(manual: false), isFalse);

    final requestsWhileStale = server.requests.length;

    gate.complete();
    expect(await stale.timeout(const Duration(seconds: 10)), isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(
      server.requests.length,
      greaterThan(requestsWhileStale),
      reason: 'drain servito dopo giro stale e seconda transizione',
    );
    expect(container.read(syncProvider).isAuthenticated, isTrue);

    server.intercept = null;

    // Flag puliti: abort senza coda, nessun giro fantasma.
    expect(await notifier.triggerSync(), isTrue);
    expect(
      await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => false,
      ),
      isFalse,
    );
    server.requests.clear();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(server.requests, isEmpty);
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

  test('init: getSession lancia (niente Secret Service): disconnesso, '
      'connect WebDAV memory-only raggiungibile', () async {
    storage.getSessionThrows = true;
    storage.memoryOnly = true;
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    // initialized non deve lanciare.
    await notifier.initialized;
    var state = container.read(syncProvider);
    expect(state.isAuthenticated, isFalse);
    expect(state.isOnline, isFalse);

    final preview = await notifier.previewWebDavConnection(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
    );
    expect(preview.memoryOnlyCredentials, isTrue);
    final ok = await notifier.connectWebDav(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
      confirmPreview: (_) async => true,
    );
    expect(ok, isTrue);
    state = container.read(syncProvider);
    expect(state.isWebDav, isTrue);
    expect(state.isAuthenticated, isTrue);
  });

  test('checkConnection WebDAV: storage che lancia = false/offline, '
      'nessuna eccezione', () async {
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
    expect(container.read(syncProvider).isOnline, isTrue);

    storage.getWebDavThrows = true;
    expect(await notifier.checkConnection(manual: true), isFalse);
    expect(container.read(syncProvider).isOnline, isFalse);
    expect(container.read(syncProvider).isAuthenticated, isTrue);
  });

  test('logout/logoutAll su sessione WebDAV: delegano a disconnect, '
      'niente revoca backend', () async {
    var backendLogoutCalls = 0;
    apiHandlerOverride = (request) async {
      if (request.url.path.contains('logout')) backendLogoutCalls++;
      return http.Response('{"ok":true}', 200);
    };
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
    expect(storage.webdav, isNotNull);

    await notifier.logout();
    expect(storage.webdav, isNull);
    expect(container.read(syncProvider).isAuthenticated, isFalse);
    expect(container.read(syncProvider).isWebDav, isTrue);
    expect(backendLogoutCalls, 0);

    expect(await connect(), isTrue);
    expect(await notifier.logoutAllDevices(), isFalse);
    expect(storage.webdav, isNull);
    expect(container.read(syncProvider).isAuthenticated, isFalse);
    expect(backendLogoutCalls, 0);
  });

  test(
    'resetOrdering WebDAV: DAO che lancia = false, nessuna eccezione',
    () async {
      final foldersDao = ThrowingFoldersDao();
      final container = makeContainer(foldersDao: foldersDao);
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
      foldersDao.throwOnGetActive = true;
      expect(await notifier.resetOrdering(), isFalse);
      expect(container.read(syncProvider).isAuthenticated, isTrue);
    },
  );

  test(
    'resetOrdering WebDAV: toggle spento o gate negato = false senza '
    'azzerare il posizionamento locale né fare rete; toggle acceso '
    'azzera e pubblica',
    () async {
      final gate = DenyingLocalNetwork()..deny = false;
      final container = makeContainer(localNetworkPermission: gate);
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
      await FoldersDao().upsert(
        const FolderRow(
          id: 'folder-1',
          name: 'Cartella',
          parentId: null,
          isExpanded: true,
          orderIndex: 3,
          updatedAt: 1000,
          deletedAt: null,
        ),
      );
      Future<int> orderIndex() async =>
          (await FoldersDao().getActive()).single.orderIndex;

      // Toggle spento: falso successo vietato, locale intatto, no rete.
      await notifier.setSyncOrdering(false);
      final requestsBefore = server.requests.length;
      expect(await notifier.resetOrdering(), isFalse);
      expect(await orderIndex(), 3);
      expect(server.requests.length, requestsBefore);

      // Toggle acceso ma gate LAN negato: validazione/gate precedono
      // l'azzeramento locale, come nel ramo backend.
      await notifier.setSyncOrdering(true);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      gate.deny = true;
      gate.interactiveCalls.clear();
      expect(await notifier.resetOrdering(), isFalse);
      expect(gate.interactiveCalls, contains(true));
      expect(await orderIndex(), 3);

      // Toggle acceso e gate superato: comportamento invariato.
      gate.deny = false;
      expect(await notifier.resetOrdering(), isTrue);
      expect(await orderIndex(), 0);
    },
  );

  test('resetOrdering WebDAV: URL salvato invalido o bundle '
      'inutilizzabile = false senza azzerare né fare rete, motivo '
      'tipizzato in card', () async {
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
    final connectedUrl = storage.webdav!.url;
    await FoldersDao().upsert(
      const FolderRow(
        id: 'folder-1',
        name: 'Cartella',
        parentId: null,
        isExpanded: true,
        orderIndex: 3,
        updatedAt: 1000,
        deletedAt: null,
      ),
    );
    Future<int> orderIndex() async =>
        (await FoldersDao().getActive()).single.orderIndex;

    // URL invalido: la validazione precede il calcolo identità
    // (che canonicalizzando lancerebbe nel catch generico).
    storage.webdav = const StoredWebDavCredentials(
      url: 'https://user:pass@cloud.example.com',
      username: 'user',
      appPassword: 'app-password',
      folder: 'Scripta',
    );
    var requestsBefore = server.requests.length;
    expect(await notifier.resetOrdering(), isFalse);
    expect(await orderIndex(), 3);
    expect(server.requests.length, requestsBefore);
    var state = container.read(syncProvider);
    expect(state.lastSyncMessageReason, SyncMessageReason.invalidUrl);
    expect(state.webdavErrorKind, WebDavErrorKind.invalidConfig);

    // Bundle inutilizzabile (password vuota): niente azzeramento
    // locale senza pubblicazione possibile, errore auth tipizzato.
    storage.webdav = StoredWebDavCredentials(
      url: connectedUrl,
      username: 'user',
      appPassword: '',
      folder: 'Scripta',
    );
    requestsBefore = server.requests.length;
    expect(await notifier.resetOrdering(), isFalse);
    expect(await orderIndex(), 3);
    expect(server.requests.length, requestsBefore);
    state = container.read(syncProvider);
    expect(state.lastSyncMessageReason, SyncMessageReason.auth);
    expect(state.webdavErrorKind, WebDavErrorKind.invalidConfig);
    expect(state.isAuthenticated, isTrue);
  });

  test('resetOrdering WebDAV: toggle ignorato durante il reset, '
      'azionabile dopo; secondo reset concorrente rifiutato', () async {
    final gate = GatedLocalNetwork();
    final container = makeContainer(localNetworkPermission: gate);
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
    await FoldersDao().upsert(
      const FolderRow(
        id: 'folder-1',
        name: 'Cartella',
        parentId: null,
        isExpanded: true,
        orderIndex: 3,
        updatedAt: 1000,
        deletedAt: null,
      ),
    );

    gate.armed = true;
    final reset = notifier.resetOrdering();
    await gate.entered.future;
    // Nella finestra del gate: spegnere il toggle non deve
    // escludere l'ordering dal giro di pubblicazione.
    await notifier.setSyncOrdering(false);
    expect(container.read(syncProvider).syncOrdering, isTrue);
    expect(await notifier.resetOrdering(), isFalse);
    gate.release.complete();
    expect(await reset, isTrue);
    expect((await FoldersDao().getActive()).single.orderIndex, 0);

    // A reset finito il toggle torna azionabile.
    await notifier.setSyncOrdering(false);
    expect(container.read(syncProvider).syncOrdering, isFalse);
  });

  test('startup: bundle residuo con sessione backend coerente rimosso; '
      'senza sessione (crash metà connect) conservato', () async {
    const bundle = StoredWebDavCredentials(
      url: 'https://cloud.example.com/remote.php/dav/files/user/Scripta',
      username: 'user',
      appPassword: 'app-password',
      folder: 'Scripta',
    );
    // Residuo da login backend: trasporto+identità backend, sessione
    // backend coerente presente, bundle inattivo mai rimosso.
    await storage.saveSession(
      const StoredSession(
        token: 'tok',
        refreshToken: 'ref',
        serverUrl: 'https://backend.example.com',
        username: 'nicola',
        userId: 'uid-1',
      ),
    );
    storage.webdav = bundle;
    await SyncMetaDao().setMetaValue('transport:v1:selected', 'backend');
    await SyncMetaDao().setAccountIdentity('https://backend.example.com|uid-1');
    var container = makeContainer();
    var notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    expect(storage.webdav, isNull, reason: 'bundle residuo rimosso');
    expect(container.read(syncProvider).isWebDav, isFalse);
    expect(container.read(syncProvider).isAuthenticated, isTrue);
    container.dispose();

    // Crash a metà connect WebDAV: sessione backend già chiusa,
    // bundle appena salvato, trasporto/identità ancora backend.
    // Indistinguibile dal residuo senza la sessione: si conserva.
    await storage.clearAuth();
    storage.webdav = bundle;
    container = makeContainer();
    notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    expect(storage.webdav, isNotNull, reason: 'bundle conservato');
    expect(container.read(syncProvider).isAuthenticated, isFalse);
  });

  // --- Recupero stato (batch 5) -------------------------------------

  Future<void> replaceRawWebDavState(String raw) async {
    final db = await AppDatabase.instance.db;
    final rows = await db.query('sync_meta');
    final row = rows.firstWhere(
      (r) => (r['key'] as String).endsWith(':state'),
    );
    await db.update(
      'sync_meta',
      {'value': raw},
      where: 'key = ?',
      whereArgs: [row['key']],
    );
  }

  Future<String?> rawWebDavState() async {
    final db = await AppDatabase.instance.db;
    final rows = await db.query('sync_meta');
    for (final row in rows) {
      if ((row['key'] as String).endsWith(':state')) {
        return row['value'] as String;
      }
    }
    return null;
  }

  Future<SyncNotifier> connectOk(ProviderContainer container) async {
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    final ok = await notifier.connectWebDav(
      url: 'https://cloud.example.com',
      username: 'user',
      password: 'app-password',
      confirmPreview: (_) async => true,
    );
    expect(ok, isTrue);
    return notifier;
  }

  test(
    'ricollegamento con stato corrotto: annullo intatto, conferma recupera',
    () async {
      await NotesDao().upsert(note(2, 'locale'));
      final container = makeContainer();
      final notifier = await connectOk(container);
      await notifier.disconnectWebDav();
      await replaceRawWebDavState('{"v":2,"vault_id":"futuro"}');
      server.requests.clear();

      // Anteprima: blocco locale prima del probe, zero richieste
      // (credenziali mai inviate, errore rete/auth non maschera).
      await expectLater(
        notifier.previewWebDavConnection(
          url: 'https://cloud.example.com',
          username: 'user',
          password: 'app-password',
        ),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.localStateUnreadable,
          ),
        ),
      );
      expect(server.requests, isEmpty);

      // Senza callback di recupero: errore tipizzato, niente reset,
      // ancora zero richieste.
      final refused = await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => true,
      );
      expect(refused, isFalse);
      expect(
        container.read(syncProvider).webdavConnectError,
        WebDavConnectError.localStateUnreadable,
      );
      expect(await rawWebDavState(), '{"v":2,"vault_id":"futuro"}');
      expect(container.read(syncProvider).isAuthenticated, isFalse);
      expect(container.read(syncProvider).isSyncing, isFalse);
      expect(server.requests, isEmpty);

      // Annullamento del dialog di recupero: nulla cambia, e il
      // dialog è stato offerto senza alcuna richiesta di rete.
      WebDavConnectError? asked;
      final cancelled = await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => true,
        confirmStateRecovery: (error) async {
          asked = error;
          return false;
        },
      );
      expect(cancelled, isFalse);
      expect(asked, WebDavConnectError.localStateUnreadable);
      expect(server.requests, isEmpty);
      expect(await rawWebDavState(), '{"v":2,"vault_id":"futuro"}');
      expect(container.read(syncProvider).isAuthenticated, isFalse);
      expect((await NotesDao().getActive()).single.content, 'locale');

      // Conferma: reset solo stato base, anteprima e primo sync.
      final recovered = await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => true,
        confirmStateRecovery: (_) async => true,
      );
      expect(recovered, isTrue);
      expect(container.read(syncProvider).isAuthenticated, isTrue);
      expect(container.read(syncProvider).webdavConnectError, isNull);
      expect((await NotesDao().getActive()).single.content, 'locale');
      expect(await rawWebDavState(), contains('"v":1'));
    },
  );

  test(
    'regressione remota da connesso: blocco tipizzato e reset recupera',
    () async {
      await NotesDao().upsert(note(2, 'v1'));
      final container = makeContainer();
      final notifier = await connectOk(container); // gen 1
      final gen1Manifest = server.fileBytes([
        ...baseSegments,
        'manifest.json',
      ])!;
      final gen1Note = server.fileBytes([
        ...baseSegments,
        'notes',
        '${note(2, '').id}.md',
      ])!;
      await NotesDao().upsert(
        NoteRow(
          id: note(2, '').id,
          title: 'Nota 2',
          content: 'v2',
          folderId: null,
          isFavorite: false,
          isPinned: false,
          orderIndex: 0,
          createdAt: 1000,
          updatedAt: 5000,
          deletedAt: null,
        ),
      );
      expect(await notifier.triggerSync(), isTrue); // gen 2

      // Ripristino server da backup gen 1.
      server.seedFile([...baseSegments, 'manifest.json'], gen1Manifest);
      server.seedFile(
        [...baseSegments, 'notes', '${note(2, '').id}.md'],
        gen1Note,
      );
      server.removePath([...baseSegments, 'manifest.prev.json']);
      server.requests.clear();

      expect(await notifier.triggerSync(), isFalse);
      final blocked = container.read(syncProvider);
      expect(
        blocked.webdavConnectError,
        WebDavConnectError.remoteStateRegressed,
      );
      expect(blocked.isSyncing, isFalse);
      expect(blocked.isAuthenticated, isTrue);
      expect(
        server.requests.where(
          (r) => const {'PUT', 'DELETE', 'MOVE'}.contains(r.method),
        ),
        isEmpty,
      );
      expect((await NotesDao().getActive()).single.content, 'v2');

      // Recupero esplicito: primo sync, nessuna versione persa.
      expect(await notifier.resetWebDavSyncStateForRecovery(), isTrue);
      expect(container.read(syncProvider).webdavConnectError, isNull);
      final contents = (await NotesDao().getActive())
          .map((n) => n.content)
          .toSet();
      expect(contents, containsAll(<String>['v1', 'v2']));
    },
  );

  test('reset recupero da non connesso: nessun effetto', () async {
    await NotesDao().upsert(note(2, 'locale'));
    final container = makeContainer();
    final notifier = container.read(syncProvider.notifier);
    await notifier.initialized;
    expect(await notifier.resetWebDavSyncStateForRecovery(), isFalse);
    expect((await NotesDao().getActive()).single.content, 'locale');
    expect(server.requests, isEmpty);
  });

  test(
    'guardia massa attiva sul giro dopo il reset di recupero',
    () async {
      for (var i = 0; i < 12; i++) {
        await NotesDao().upsert(note(100 + i, 'N$i'));
      }
      final container = makeContainer();
      final notifier = await connectOk(container);

      // Altro dispositivo cancella tutto: manifest tombstone gen+1.
      final seen = WebDavManifest.decode(
        server.fileBytes([...baseSegments, 'manifest.json'])!,
      );
      final emptied = WebDavManifest(
        vaultId: seen.vaultId,
        generation: seen.generation + 1,
        prevManifestSha256: null,
        generatedAt: seen.generatedAt + 100000,
        folders: seen.folders,
        notes: [
          for (final n in seen.notes)
            WebDavManifestNote(
              note: NoteChangeDto(
                id: n.note.id,
                title: n.note.title,
                content: n.note.content,
                folderId: n.note.folderId,
                isFavorite: n.note.isFavorite,
                isPinned: n.note.isPinned,
                orderIndex: n.note.orderIndex,
                createdAt: n.note.createdAt,
                updatedAt: seen.generatedAt + 90000,
                deletedAt: seen.generatedAt + 90000,
              ),
              contentUpdatedAt: n.contentUpdatedAt,
              sha256: n.sha256,
              size: n.size,
            ),
        ],
        attachments: seen.attachments,
        ordering: seen.ordering,
      );
      // prev coerente con la catena vista: il blocco deve essere la
      // guardia massa, non l'anti-regressione.
      final chained = WebDavManifest(
        vaultId: emptied.vaultId,
        generation: emptied.generation,
        prevManifestSha256: sha256
            .convert(server.fileBytes([...baseSegments, 'manifest.json'])!)
            .toString(),
        generatedAt: emptied.generatedAt,
        folders: emptied.folders,
        notes: emptied.notes,
        attachments: emptied.attachments,
        ordering: emptied.ordering,
      );
      // Blocco di recupero corrente (manifest riscritto a pari
      // generation): il reset richiede un errore che lo giustifichi.
      final rewritten = WebDavManifest(
        vaultId: seen.vaultId,
        generation: seen.generation,
        prevManifestSha256: null,
        generatedAt: seen.generatedAt + 50000,
        folders: seen.folders,
        notes: seen.notes,
        attachments: seen.attachments,
        ordering: seen.ordering,
      );
      server.seedFile([...baseSegments, 'manifest.json'], rewritten.encode());
      expect(await notifier.triggerSync(), isFalse);
      expect(
        container.read(syncProvider).webdavConnectError,
        WebDavConnectError.remoteStateRegressed,
      );
      server.seedFile([...baseSegments, 'manifest.json'], chained.encode());

      expect(await notifier.resetWebDavSyncStateForRecovery(), isFalse);
      expect(notifier.pendingFullResync, isNotNull);
      expect(await NotesDao().getActive(), hasLength(12));
      expect(container.read(syncProvider).isSyncing, isFalse);
    },
  );

  test(
    'ricollegamento con storia parziale: anteprima bloccata pre-probe, '
    'recupero offerto e sblocca',
    () async {
      await NotesDao().upsert(note(2, 'locale'));
      final container = makeContainer();
      final notifier = await connectOk(container);
      await notifier.disconnectWebDav();
      // Hash+generation senza vault, base vuota: anteprima non deve
      // dare vaultMismatch=false né inviare credenziali.
      await replaceRawWebDavState(
        '{"v":1,"manifest_hash":"deadbeef","manifest_generation":5,'
        '"base":{},"files":{}}',
      );
      server.requests.clear();
      await expectLater(
        notifier.previewWebDavConnection(
          url: 'https://cloud.example.com',
          username: 'user',
          password: 'app-password',
        ),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.localStateInconsistent,
          ),
        ),
      );
      expect(server.requests, isEmpty);

      WebDavConnectError? asked;
      final recovered = await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        confirmPreview: (_) async => true,
        confirmStateRecovery: (error) async {
          asked = error;
          // Dialog offerto prima di qualsiasi richiesta.
          expect(server.requests, isEmpty);
          return true;
        },
      );
      expect(asked, WebDavConnectError.localStateInconsistent);
      expect(recovered, isTrue);
      expect(container.read(syncProvider).isAuthenticated, isTrue);
      expect((await NotesDao().getActive()).single.content, 'locale');
    },
  );

  test(
    'reset recupero senza blocco corrente: no-op, base sana intatta; '
    'altre identità e settings intatti al reset vero',
    () async {
      await NotesDao().upsert(note(2, 'v1'));
      final container = makeContainer();
      final notifier = await connectOk(container);
      final healthyRaw = await rawWebDavState();
      expect(healthyRaw, contains('"vault_id"'));
      server.requests.clear();

      // Nessun errore di recupero corrente: niente azzeramento.
      expect(await notifier.resetWebDavSyncStateForRecovery(), isFalse);
      expect(await rawWebDavState(), healthyRaw);
      expect(server.requests, isEmpty);
      expect(container.read(syncProvider).isAuthenticated, isTrue);

      // Blocco vero, poi risolto da un giro riuscito mentre il
      // dialog sarebbe aperto: il reset tardivo resta no-op.
      final manifest = server.fileBytes([...baseSegments, 'manifest.json'])!;
      server.removePath([...baseSegments, 'manifest.json']);
      server.removePath([...baseSegments, 'manifest.prev.json']);
      expect(await notifier.triggerSync(), isFalse);
      expect(
        container.read(syncProvider).webdavConnectError,
        WebDavConnectError.remoteStateRegressed,
      );
      server.seedFile([...baseSegments, 'manifest.json'], manifest);
      expect(await notifier.triggerSync(), isTrue);
      expect(container.read(syncProvider).webdavConnectError, isNull);
      final resolvedRaw = await rawWebDavState();
      expect(await notifier.resetWebDavSyncStateForRecovery(), isFalse);
      expect(await rawWebDavState(), resolvedRaw);

      // Reset vero: stato di altra identità e settings intatti.
      await SyncMetaDao().setMetaValue(
        'webdav:v1:altra-identita:state',
        '{"v":1,"vault_id":"altra","manifest_hash":"h"}',
      );
      await notifier.setSyncOrdering(false);
      server.removePath([...baseSegments, 'manifest.json']);
      expect(await notifier.triggerSync(), isFalse);
      expect(
        container.read(syncProvider).webdavConnectError,
        WebDavConnectError.remoteStateRegressed,
      );
      expect(await notifier.resetWebDavSyncStateForRecovery(), isTrue);
      expect(
        await SyncMetaDao().getMetaValue('webdav:v1:altra-identita:state'),
        '{"v":1,"vault_id":"altra","manifest_hash":"h"}',
      );
      expect(container.read(syncProvider).syncOrdering, isFalse);
      expect((await NotesDao().getActive()).single.content, 'v1');
    },
  );

  test(
    'blocco recupero di altra identità da connesso: errore non offre '
    'reset sulla base attiva',
    () async {
      await NotesDao().upsert(note(2, 'v1'));
      final container = makeContainer();
      final notifier = await connectOk(container);
      final healthyRaw = await rawWebDavState();
      // Stato parziale di un'altra cartella/identità candidata.
      await WebDavStateStore.forCredentials(
        const StoredWebDavCredentials(
          url: 'https://cloud.example.com/remote.php/dav/files/user/Altra',
          username: 'user',
          appPassword: 'app-password',
          folder: 'Altra',
        ),
      ).save(WebDavSyncState(vaultId: 'vault-solo'));
      server.requests.clear();

      final refused = await notifier.connectWebDav(
        url: 'https://cloud.example.com',
        username: 'user',
        password: 'app-password',
        folder: 'Altra',
        confirmPreview: (_) async => true,
      );
      expect(refused, isFalse);
      expect(server.requests, isEmpty);
      final state = container.read(syncProvider);
      expect(state.isAuthenticated, isTrue);
      // Nessun errore di recupero attribuito alla sessione attiva:
      // la card non offre il reset e il provider lo rifiuta.
      expect(state.webdavConnectError, isNull);
      expect(await notifier.resetWebDavSyncStateForRecovery(), isFalse);
      expect(await rawWebDavState(), healthyRaw);
    },
  );
}
