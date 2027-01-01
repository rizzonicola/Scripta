import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:scripta/core/database/sync_meta_dao.dart';
import 'package:scripta/core/l10n/app_localizations.dart';
import 'package:scripta/core/l10n/localization_delegates.dart';
import 'package:scripta/core/services/secure_storage_provider.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:scripta/features/settings/presentation/account_sync_section.dart';
import 'package:scripta/features/sync/models/sync_config.dart';
import 'package:scripta/features/sync/providers/sync_provider.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemorySecureStorage extends SecureStorageService {
  _MemorySecureStorage() : super(null);

  @override
  Future<StoredSession?> getSession() async => null;

  @override
  Future<String?> getServerUrl() async => null;

  @override
  Future<String?> getUsername() async => null;

  @override
  Future<StoredWebDavCredentials?> getWebDavCredentials() async => null;

  @override
  Future<void> clearWebDavCredentials() async {}
}

/// sync_meta in memoria: l'init del notifier legge il trasporto
/// persistito dal DAO; senza questo toccherebbe il database reale.
class _MemorySyncMetaDao extends SyncMetaDao {
  final _values = <String, String>{};

  @override
  Future<bool> hasFreshLibraryMarker() async => true;

  @override
  Future<int> getSyncCursor() async => 0;

  @override
  Future<void> setSyncCursor(int millis) async {}

  @override
  Future<String?> getAccountIdentity() async => null;

  @override
  Future<void> setAccountIdentity(String identity) async {}

  @override
  Future<String?> getMetaValue(String key, {dynamic executor}) async =>
      _values[key];

  @override
  Future<void> setMetaValue(
    String key,
    String value, {
    dynamic executor,
  }) async {
    _values[key] = value;
  }

  @override
  Future<void> deleteMetaValue(String key, {dynamic executor}) async {
    _values.remove(key);
  }

  @override
  Future<int> deleteMetaByPrefix(String prefix, {dynamic executor}) async {
    final keys = _values.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in keys) {
      _values.remove(k);
    }
    return keys.length;
  }

  @override
  Future<void> clearSyncState({required String accountIdentity}) async {
    _values.clear();
  }
}

/// Notifier finto: stato iniettabile e metodi WebDAV registrati, senza
/// rete né storage. L'init reale viene atteso e poi lo stato desiderato
/// viene riapplicato (l'init lo sovrascriverebbe dai prefs vuoti).
class _FakeSyncNotifier extends SyncNotifier {
  // ignore: use_super_parameters
  _FakeSyncNotifier(Ref ref, SyncApiService api, SecureStorageService storage)
    : super(ref, api, storage, syncMetaDao: _MemorySyncMetaDao());

  int previewCalls = 0;
  int connectCalls = 0;
  int disconnectCalls = 0;
  WebDavConnectPreview? confirmedPreview;

  void debugSetState(SyncConfig config) => state = config;

  @override
  Future<WebDavConnectPreview> previewWebDavConnection({
    required String url,
    required String username,
    required String password,
    String folder = 'Scripta',
  }) async {
    previewCalls++;
    return WebDavConnectPreview(
      host: 'cloud.example.com',
      folder: folder,
      isLanHttp: false,
      memoryOnlyCredentials: false,
      localNoteCount: 2,
      remoteNoteCount: 3,
      remoteHasUnknownFiles: false,
      remoteEmpty: false,
      vaultMismatch: false,
      requiresAccountSwitchWipe: false,
    );
  }

  @override
  Future<bool> connectWebDav({
    required String url,
    required String username,
    required String password,
    String folder = 'Scripta',
    Future<bool> Function(WebDavConnectPreview preview)? confirmPreview,
    AccountSwitchConfirmation? confirmAccountSwitch,
  }) async {
    connectCalls++;
    final preview = await previewWebDavConnection(
      url: url,
      username: username,
      password: password,
      folder: folder,
    );
    if (confirmPreview != null && !await confirmPreview(preview)) {
      return false;
    }
    confirmedPreview = preview;
    state = state.copyWith(
      transport: SyncTransport.webdav,
      serverUrl: url,
      username: () => username,
      webdavHost: () => 'cloud.example.com',
      webdavFolder: () => folder,
      isAuthenticated: true,
      isOnline: true,
      quotaKnown: false,
      lastSyncMessage: () => 'ok',
      lastSyncMessageKind: () => SyncMessageKind.success,
    );
    return true;
  }

  @override
  Future<void> disconnectWebDav() async {
    disconnectCalls++;
    state = state.copyWith(isAuthenticated: false, isOnline: false);
  }
}

Future<_FakeSyncNotifier> _pumpSection(
  WidgetTester tester, {
  SyncConfig config = const SyncConfig(),
}) async {
  late _FakeSyncNotifier notifier;
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(_MemorySecureStorage()),
      syncApiServiceProvider.overrideWithValue(
        SyncApiService(MockClient((request) async => http.Response('ok', 200))),
      ),
      syncProvider.overrideWith((ref) {
        notifier = _FakeSyncNotifier(
          ref,
          ref.read(syncApiServiceProvider),
          ref.read(secureStorageProvider),
        );
        return notifier;
      }),
    ],
  );
  addTearDown(container.dispose);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(
        localizationsDelegates: kAppLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SingleChildScrollView(child: AccountSyncSection()),
        ),
      ),
    ),
  );
  await tester.pump();
  await notifier.initialized;
  notifier.debugSetState(config);
  await tester.pump();
  return notifier;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
  });

  testWidgets(
    'non connesso: header, badge, selettore due segmenti, trigger spenti',
    (tester) async {
      await _pumpSection(tester);

      expect(find.text('SYNCHRONIZATION'), findsOneWidget);
      expect(find.text('Not connected'), findsOneWidget);
      expect(find.text('Online'), findsNothing);
      // Niente ultimo sync se non esiste.
      expect(find.textContaining('Last sync'), findsNothing);

      final segmented = tester.widget<SegmentedButton<SyncTransport>>(
        find.byType(SegmentedButton<SyncTransport>),
      );
      expect(segmented.segments, hasLength(2));
      expect(segmented.selected, {SyncTransport.backend});
      expect(segmented.showSelectedIcon, isTrue);
      expect(find.text('Scripta Server'), findsOneWidget);
      expect(find.text('WebDAV'), findsOneWidget);
      expect(find.text('Your dedicated Scripta server'), findsOneWidget);

      // Form backend invariato.
      expect(find.text('Backend Server URL'), findsOneWidget);
      expect(find.text('Login / Connect to Server'), findsOneWidget);

      // Trigger disabilitati da non connesso.
      final switches = tester.widgetList<SwitchListTile>(
        find.byType(SwitchListTile),
      );
      expect(switches, isNotEmpty);
      expect(switches.every((tile) => tile.onChanged == null), isTrue);
      final syncNow = tester.widget<FilledButton>(
        find.ancestor(
          of: find.text('Sync Now'),
          matching: find.byType(FilledButton),
        ),
      );
      expect(syncNow.onPressed, isNull);
    },
  );

  testWidgets('segmento WebDAV: form, aiuto password app, opzioni avanzate', (
    tester,
  ) async {
    await _pumpSection(tester);

    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.text('Nextcloud or another cloud of yours (WebDAV)'),
      findsOneWidget,
    );
    expect(find.text('Your cloud address'), findsOneWidget);
    expect(
      find.text('Paste your Nextcloud address: we handle the rest.'),
      findsOneWidget,
    );
    expect(find.text('App password'), findsOneWidget);
    expect(find.text('Connect and sync'), findsOneWidget);
    // Niente chip preset provider.
    expect(find.text('ownCloud'), findsNothing);
    expect(find.text('Nextcloud'), findsNothing);

    // Aiuto espandibile: passi Nextcloud + 2FA + spazi.
    await tester.ensureVisible(find.text('How to create an app password'));
    await tester.pump();
    await tester.tap(find.text('How to create an app password'));
    await tester.pump();
    expect(find.textContaining('Devices & sessions'), findsOneWidget);
    expect(find.textContaining('two-factor'), findsOneWidget);
    expect(find.textContaining('spaces are removed'), findsOneWidget);

    // Opzioni avanzate collassate: cartella con default Scripta.
    expect(find.text('Folder name'), findsNothing);
    await tester.ensureVisible(find.text('Advanced options'));
    await tester.pump();
    await tester.tap(find.text('Advanced options'));
    await tester.pump();
    expect(find.text('Folder name'), findsOneWidget);
    final folderField = tester.widget<TextField>(
      find.ancestor(
        of: find.text('Folder name'),
        matching: find.byType(TextField),
      ),
    );
    expect(folderField.controller?.text, 'Scripta');
  });

  testWidgets('avviso LAN dedicato WebDAV digitando un URL http locale', (
    tester,
  ) async {
    await _pumpSection(tester);
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.enterText(
      find.byType(TextField).first,
      'http://192.168.1.10/nextcloud',
    );
    await tester.pump();

    expect(
      find.text('Unencrypted connection on the local network or VPN'),
      findsOneWidget,
    );
    expect(find.textContaining('app password and notes'), findsOneWidget);
  });

  testWidgets(
    'flusso WebDAV: conferma host, anteprima conteggi, connesso, disconnetti',
    (tester) async {
      final notifier = await _pumpSection(tester);
      await tester.tap(find.text('WebDAV'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'https://cloud.example.com');
      await tester.enterText(fields.at(1), 'mario.rossi');
      await tester.enterText(fields.at(2), 'app-password');
      await tester.pump();

      final cta = find.ancestor(
        of: find.text('Connect and sync'),
        matching: find.byType(FilledButton),
      );
      await tester.ensureVisible(cta);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(cta);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Dialog pre-invio: host e scope, credenziali non ancora inviate.
      expect(find.text('Send credentials to this host?'), findsOneWidget);
      expect(find.textContaining('cloud.example.com'), findsWidgets);
      expect(notifier.previewCalls, 0);
      expect(notifier.connectCalls, 0);

      await tester.tap(find.text('Send and check'));
      await tester.pump(const Duration(milliseconds: 300));

      // Anteprima con conteggi.
      expect(notifier.previewCalls, 1);
      expect(find.text('First sync preview'), findsOneWidget);
      expect(find.textContaining('Notes on this device: 2'), findsOneWidget);
      expect(
        find.textContaining('already in the cloud folder: 3'),
        findsOneWidget,
      );
      expect(notifier.connectCalls, 1);

      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Connect and sync'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      expect(notifier.connectCalls, 1);
      expect(notifier.confirmedPreview?.host, 'cloud.example.com');

      // Stato connesso WebDAV: chip, host · cartella, note in chiaro,
      // niente logout-all, niente selettore.
      expect(find.text('WEBDAV'), findsOneWidget);
      expect(find.text('BETA'), findsOneWidget);
      expect(find.text('cloud.example.com · Scripta'), findsOneWidget);
      expect(
        find.text('Notes are stored unencrypted in your cloud folder'),
        findsOneWidget,
      );
      expect(find.text('Sign out of all devices'), findsNothing);
      expect(find.byType(SegmentedButton<SyncTransport>), findsNothing);
      expect(find.text('Disconnect'), findsOneWidget);

      // Lascia scadere lo SnackBar di successo.
      await tester.pump(const Duration(seconds: 5));

      // Disconnetti dichiara la semantica.
      await tester.ensureVisible(find.text('Disconnect'));
      await tester.pump();
      await tester.tap(find.text('Disconnect'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Disconnect WebDAV?'), findsOneWidget);
      expect(find.textContaining('notes stay untouched'), findsOneWidget);
      expect(notifier.disconnectCalls, 0);

      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Disconnect'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      expect(notifier.disconnectCalls, 1);
      expect(find.text('Not connected'), findsOneWidget);
      // Si resta sul form WebDAV.
      expect(find.text('Your cloud address'), findsOneWidget);
    },
  );

  testWidgets('annullare la conferma host non invia credenziali', (
    tester,
  ) async {
    final notifier = await _pumpSection(tester);
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'https://cloud.example.com');
    await tester.enterText(fields.at(1), 'mario.rossi');
    await tester.enterText(fields.at(2), 'app-password');
    await tester.pump();

    final cta = find.ancestor(
      of: find.text('Connect and sync'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(cta);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(milliseconds: 300));

    expect(notifier.previewCalls, 0);
    expect(notifier.connectCalls, 0);
    expect(find.text('Connect and sync'), findsOneWidget);
  });

  testWidgets('connesso backend: chip, logout-all, niente selettore', (
    tester,
  ) async {
    await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.backend,
        serverUrl: 'https://sync.example.com',
        username: 'mario.rossi',
        isAuthenticated: true,
        isOnline: true,
      ),
    );

    expect(find.text('SCRIPTA SERVER'), findsOneWidget);
    expect(find.text('WEBDAV'), findsNothing);
    expect(find.text('mario.rossi'), findsOneWidget);
    expect(find.text('https://sync.example.com'), findsOneWidget);
    expect(find.text('Sign out of all devices'), findsOneWidget);
    expect(find.text('Disconnect'), findsOneWidget);
    expect(find.byType(SegmentedButton<SyncTransport>), findsNothing);
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('connesso WebDAV da stato: chip BETA e host · cartella', (
    tester,
  ) async {
    await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        serverUrl: 'https://cloud.example.com',
        username: 'mario.rossi',
        webdavHost: 'cloud.example.com',
        webdavFolder: 'Note',
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: false,
      ),
    );

    expect(find.text('WEBDAV'), findsOneWidget);
    expect(find.text('BETA'), findsOneWidget);
    expect(find.text('cloud.example.com · Note'), findsOneWidget);
    expect(find.text('Sign out of all devices'), findsNothing);
    // Quota sconosciuta: mai "0 B".
    expect(find.textContaining('0 B'), findsNothing);
  });
}
