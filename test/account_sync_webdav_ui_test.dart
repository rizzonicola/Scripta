import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'dart:async';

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
import 'package:scripta/features/sync/webdav/webdav_errors.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemorySecureStorage extends SecureStorageService {
  _MemorySecureStorage({this.memoryOnly = false}) : super(null);

  final bool memoryOnly;

  @override
  bool get isWebDavCredentialsMemoryOnly => memoryOnly;

  @override
  Future<bool> probeWebDavCredentialsMemoryOnly() async => memoryOnly;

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
  bool connectThrows = false;
  int disconnectCalls = 0;
  bool disconnectResult = true;
  bool disconnectThrows = false;
  int resetStateCalls = 0;
  bool resetStateResult = true;
  bool resetStateThrows = false;
  Completer<void>? resetStateGate;
  int logoutCalls = 0;
  int loginCalls = 0;
  bool loginThrows = false;
  Completer<void>? loginGate;
  int resetOrderingCalls = 0;
  Completer<void>? resetOrderingGate;
  bool resetOrderingResult = true;
  int setSyncOrderingCalls = 0;
  int acceptFullResyncCalls = 0;
  int dismissFullResyncCalls = 0;
  int triggerSyncCalls = 0;
  Completer<void>? acceptFullResyncGate;
  WebDavConnectPreview? confirmedPreview;
  WebDavConnectPreview? previewOverride;
  Completer<void>? connectGate;
  Completer<void>? connectGateAfterPreview;
  WebDavErrorKind? fakeErrorKind;
  FullResyncConfirmation? fakePendingFullResync;

  @override
  WebDavErrorKind? get lastWebDavErrorKind =>
      fakeErrorKind ?? super.lastWebDavErrorKind;

  @override
  FullResyncConfirmation? get pendingFullResync => fakePendingFullResync;

  void debugSetState(SyncConfig config) => state = config;

  @override
  Future<WebDavConnectPreview> previewWebDavConnection({
    required String url,
    required String username,
    required String password,
    String folder = 'Scripta',
  }) async {
    previewCalls++;
    if (previewOverride != null) return previewOverride!;
    return WebDavConnectPreview(
      host: 'cloud.example.com',
      folder: folder,
      isUnencryptedHttp: false,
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
    Future<bool> Function(WebDavConnectError error)? confirmStateRecovery,
  }) async {
    connectCalls++;
    if (connectThrows) throw StateError('connect esplosa');
    if (connectGate != null) await connectGate!.future;
    final preview = await previewWebDavConnection(
      url: url,
      username: username,
      password: password,
      folder: folder,
    );
    if (confirmPreview != null && !await confirmPreview(preview)) {
      return false;
    }
    if (connectGateAfterPreview != null) {
      await connectGateAfterPreview!.future;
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
  Future<bool> resetWebDavSyncStateForRecovery() async {
    resetStateCalls++;
    if (resetStateGate != null) await resetStateGate!.future;
    if (resetStateThrows) throw StateError('reset esploso');
    if (resetStateResult) {
      state = state.copyWith(
        webdavConnectError: () => null,
        lastSyncMessageKind: () => SyncMessageKind.success,
      );
    }
    return resetStateResult;
  }

  @override
  Future<bool> acceptPendingFullResync() async {
    acceptFullResyncCalls++;
    if (acceptFullResyncGate != null) await acceptFullResyncGate!.future;
    fakePendingFullResync = null;
    return true;
  }

  @override
  void dismissPendingFullResync() {
    dismissFullResyncCalls++;
    fakePendingFullResync = null;
  }

  @override
  Future<bool> triggerSync({
    bool manual = true,
    bool fromTransitionDrain = false,
  }) async {
    triggerSyncCalls++;
    return true;
  }

  @override
  Future<bool> disconnectWebDav() async {
    disconnectCalls++;
    if (disconnectThrows) throw StateError('disconnect esplosa');
    if (!disconnectResult) return false;
    state = state.copyWith(isAuthenticated: false, isOnline: false);
    return true;
  }

  @override
  Future<bool> login({
    required String serverUrl,
    required String username,
    required String password,
    AccountSwitchConfirmation? confirmAccountSwitch,
  }) async {
    loginCalls++;
    if (loginGate != null) await loginGate!.future;
    if (loginThrows) throw StateError('login esploso');
    state = state.copyWith(
      transport: SyncTransport.backend,
      serverUrl: serverUrl,
      username: () => username,
      isAuthenticated: true,
      isOnline: true,
      lastSyncMessageKind: () => SyncMessageKind.success,
    );
    return true;
  }

  @override
  Future<bool> resetOrdering() async {
    resetOrderingCalls++;
    if (resetOrderingGate != null) await resetOrderingGate!.future;
    return resetOrderingResult;
  }

  @override
  Future<void> setSyncOrdering(bool value) async {
    setSyncOrderingCalls++;
    state = state.copyWith(syncOrdering: value);
  }

  @override
  Future<void> logout() async {
    logoutCalls++;
    state = state.copyWith(isAuthenticated: false, isOnline: false);
  }
}

Future<_FakeSyncNotifier> _pumpSection(
  WidgetTester tester, {
  SyncConfig config = const SyncConfig(),
  Size? surfaceSize,
  double textScale = 1,
  bool memoryOnlyCredentials = false,
  Locale locale = const Locale('en'),
  bool disableAnimations = false,
}) async {
  if (surfaceSize != null) {
    tester.view.physicalSize = surfaceSize;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }
  late _FakeSyncNotifier notifier;
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(
        _MemorySecureStorage(memoryOnly: memoryOnlyCredentials),
      ),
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
      child: MaterialApp(
        locale: locale,
        localizationsDelegates: kAppLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: disableAnimations,
          ),
          child: child!,
        ),
        home: const Scaffold(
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

      // Trigger disabilitati da non connesso; lo switch sicurezza
      // (il primo) resta azionabile: serve prima di collegarsi.
      final switches = tester
          .widgetList<SwitchListTile>(find.byType(SwitchListTile))
          .toList();
      expect(switches, isNotEmpty);
      expect(switches.first.onChanged, isNotNull);
      expect(switches.skip(1).every((tile) => tile.onChanged == null), isTrue);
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
    expect(
      find.textContaining('app password, notes and attachments'),
      findsOneWidget,
    );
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
      expect(find.text('BETA'), findsNothing);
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

  testWidgets('disconnect WebDAV fallita: snackbar retry, busy rilasciato', (
    tester,
  ) async {
      final notifier = await _pumpSection(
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
      notifier.disconnectResult = false;
      await tester.ensureVisible(find.text('Disconnect'));
      await tester.pump();
      await tester.tap(find.text('Disconnect'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Disconnect'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(notifier.disconnectCalls, 1);
      // Snackbar con retry e sessione ancora attiva.
    expect(find.textContaining('Disconnect failed'), findsOneWidget);
      expect(find.textContaining('Try again'), findsOneWidget);
      // Busy rilasciato: il pulsante è di nuovo premibile.
      final button = tester.widget<TextButton>(
        find.ancestor(
          of: find.text('Disconnect'),
          matching: find.byType(TextButton),
        ),
      );
      expect(button.onPressed, isNotNull);
      await tester.pump(const Duration(seconds: 5));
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

  testWidgets('connesso WebDAV da stato: chip e host · cartella', (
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
    expect(find.text('BETA'), findsNothing);
    expect(find.text('cloud.example.com · Note'), findsOneWidget);
    expect(find.text('Sign out of all devices'), findsNothing);
    // Quota sconosciuta: mai "0 B".
    expect(find.textContaining('0 B'), findsNothing);
  });

  testWidgets('prefill separato: backend non finisce nel form cloud', (
    tester,
  ) async {
    await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.backend,
        serverUrl: 'https://sync.example.com',
        username: 'backend.user',
      ),
    );
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final fields = tester
        .widgetList<TextField>(find.byType(TextField))
        .toList();
    expect(fields[0].controller?.text, isEmpty);
    expect(fields[1].controller?.text, isEmpty);
  });

  testWidgets('prefill separato: URL DAV non finisce nel form backend', (
    tester,
  ) async {
    await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        serverUrl: 'https://cloud.example.com/nextcloud/remote.php/dav/files/mario.rossi/Note',
        username: 'mario.rossi',
        webdavFolder: 'Note',
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    // Selettore già su WebDAV, indirizzo cloud senza percorso DAV.
    var fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields[0].controller?.text, isEmpty);
    expect(fields[1].controller?.text, 'mario.rossi');
    await tester.tap(find.text('Scripta Server'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields[0].controller?.text, isEmpty);
    expect(fields[1].controller?.text, isEmpty);
  });

  testWidgets('race init: selettore segue trasporto scoperto dopo', (
    tester,
  ) async {
    final notifier = await _pumpSection(tester);
    expect(find.text('Backend Server URL'), findsOneWidget);
    notifier.debugSetState(
      const SyncConfig(
        transport: SyncTransport.webdav,
        serverUrl: 'https://cloud.example.com',
        username: 'mario.rossi',
        webdavFolder: 'Note',
      ),
    );
    await tester.pump();
    expect(find.text('Your cloud address'), findsOneWidget);
    final segmented = tester.widget<SegmentedButton<SyncTransport>>(
      find.byType(SegmentedButton<SyncTransport>),
    );
    expect(segmented.selected, {SyncTransport.webdav});
  });

  testWidgets('card WebDAV: un solo messaggio localizzato, niente grezzo', (
    tester,
  ) async {
    await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: false,
        lastSyncMessage: 'Credenziali WebDAV rifiutate: testo grezzo',
        lastSyncMessageKind: SyncMessageKind.error,
        lastError: 'Credenziali WebDAV rifiutate: testo grezzo',
        webdavErrorKind: WebDavErrorKind.authentication,
      ),
    );
    await tester.pump();
    expect(find.textContaining('WebDAV credentials rejected'), findsOneWidget);
    expect(find.textContaining('testo grezzo'), findsNothing);
    // liveRegion sul messaggio.
    expect(
      find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.liveRegion == true,
      ),
      findsWidgets,
    );
  });

  testWidgets('validazione locale: errorText, focus, cartella espansa', (
    tester,
  ) async {
    final notifier = await _pumpSection(tester);
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'http://cloud.example.com');
    await tester.enterText(fields.at(1), 'mario/rossi');
    // password vuota; cartella invalida nelle opzioni avanzate chiuse.
    await tester.ensureVisible(find.text('Advanced options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Advanced options'));
    await tester.pump();
    await tester.enterText(fields.at(3), 'a/b');
    await tester.tap(find.text('Advanced options'));
    await tester.pump();

    final cta = find.ancestor(
      of: find.text('Connect and sync'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pumpAndSettle();
    await tester.tap(cta);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(AlertDialog), findsNothing);
    expect(notifier.connectCalls, 0);
    expect(
      find.textContaining(
        'Block unencrypted HTTP to server names and public addresses',
      ),
      findsWidgets,
    );
    expect(find.textContaining('without slashes'), findsWidgets);
    expect(find.text('Required field'), findsOneWidget);
    // Cartella invalida: sezione riespansa con il suo errore.
    expect(find.text('Folder name'), findsOneWidget);
    expect(find.textContaining('single folder name'), findsOneWidget);
    // Focus sul primo campo invalido.
    final urlField = tester.widget<TextField>(fields.at(0));
    expect(urlField.focusNode?.hasFocus, isTrue);
  });

  testWidgets('dialog credenziali: scheme://host:porta e cartella effettiva', (
    tester,
  ) async {
    await _pumpSection(tester);
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final fields = find.byType(TextField);
    await tester.enterText(
      fields.at(0),
      'https://cloud.example.com:8443/remote.php/dav/files/mario.rossi/NotePrecise',
    );
    await tester.enterText(fields.at(1), 'mario.rossi');
    await tester.enterText(fields.at(2), 'app-password');
    final cta = find.ancestor(
      of: find.text('Connect and sync'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pumpAndSettle();
    await tester.tap(cta);
    await tester.pump(const Duration(milliseconds: 300));
    final dialog = find.byType(AlertDialog);
    expect(
      find.descendant(
        of: dialog,
        matching: find.textContaining('https://cloud.example.com:8443'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.textContaining('NotePrecise')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.textContaining('remote.php')),
      findsNothing,
    );
    // Target 48dp sui pulsanti del dialog.
    final cancelSize = tester.getSize(
      find.ancestor(of: find.text('Cancel'), matching: find.byType(TextButton)),
    );
    final sendSize = tester.getSize(
      find.ancestor(
        of: find.text('Send and check'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(cancelSize.height, greaterThanOrEqualTo(48));
    expect(sendSize.height, greaterThanOrEqualTo(48));
  });

  testWidgets(
    'dialog credenziali: path DAV senza cartella dichiara la richiesta',
    (tester) async {
      await _pumpSection(tester);
      await tester.tap(find.text('WebDAV'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(1), 'mario.rossi');
      await tester.enterText(fields.at(2), 'app-password');
      await tester.ensureVisible(find.text('Advanced options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Advanced options'));
      await tester.pump();
      await tester.enterText(fields.at(3), 'NoteRichiesta');

      Future<void> checkDialog(String url, String forbidden) async {
        await tester.enterText(fields.at(0), url);
        final cta = find.ancestor(
          of: find.text('Connect and sync'),
          matching: find.byType(FilledButton),
        );
        await tester.ensureVisible(cta);
        await tester.pumpAndSettle();
        await tester.tap(cta);
        await tester.pump(const Duration(milliseconds: 300));
        final dialog = find.byType(AlertDialog);
        expect(dialog, findsOneWidget);
        // Cartella effettiva = quella richiesta, che la discovery
        // aggiunge al path DAV preciso senza cartella.
        expect(
          find.descendant(
            of: dialog,
            matching: find.textContaining('NoteRichiesta'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: dialog, matching: find.textContaining(forbidden)),
          findsNothing,
        );
        expect(
          find.descendant(
            of: dialog,
            matching: find.textContaining('$forbidden /'),
          ),
          findsNothing,
        );
        await tester.tap(find.text('Cancel'));
        await tester.pump(const Duration(milliseconds: 300));
      }

      // dav/files/<username> senza cartella: non lo username.
      await checkDialog(
        'https://cloud.example.com/remote.php/dav/files/mario.rossi',
        'mario.rossi',
      );
      // Legacy remote.php/webdav senza cartella: non "webdav".
      await checkDialog(
        'https://cloud.example.com/remote.php/webdav',
        'webdav',
      );
    },
  );

  testWidgets('anteprima ricca: conteggi neutri, cartella, quota, prev', (
    tester,
  ) async {
    final notifier = await _pumpSection(tester);
    notifier.previewOverride = const WebDavConnectPreview(
      host: 'cloud.example.com',
      folder: 'Note',
      isUnencryptedHttp: false,
      memoryOnlyCredentials: true,
      localNoteCount: 1,
      remoteNoteCount: 1,
      remoteHasUnknownFiles: false,
      remoteEmpty: false,
      vaultMismatch: false,
      requiresAccountSwitchWipe: false,
      folderExists: false,
      manifestRecoveredFromPrev: true,
      quotaKnown: true,
      quotaUsedBytes: 1024,
      quotaAvailableBytes: 2048,
      remoteNoteBytes: 2048,
      remoteAttachmentCount: 2,
      remoteAttachmentBytes: 1048576,
    );
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'https://cloud.example.com');
    await tester.enterText(fields.at(1), 'mario.rossi');
    await tester.enterText(fields.at(2), 'app-password');
    final cta = find.ancestor(
      of: find.text('Connect and sync'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pumpAndSettle();
    await tester.tap(cta);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Send and check'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Notes on this device: 1'), findsOneWidget);
    expect(
      find.textContaining(
        'Remote library: 1 notes (2.0 KB), 2 attachments (1.0 MB)',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('Folder to create'), findsOneWidget);
    expect(find.textContaining('previous valid copy'), findsOneWidget);
    expect(find.textContaining('used: 1.0 KB'), findsOneWidget);
    expect(find.textContaining('available: 2.0 KB'), findsOneWidget);
    expect(find.textContaining('kept in memory only'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('attesa lunga dichiarata, niente annulla finto', (tester) async {
    final notifier = await _pumpSection(tester);
    notifier.connectGate = Completer<void>();
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'https://cloud.example.com');
    await tester.enterText(fields.at(1), 'mario.rossi');
    await tester.enterText(fields.at(2), 'app-password');
    final cta = find.ancestor(
      of: find.text('Connect and sync'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pumpAndSettle();
    await tester.tap(cta);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Send and check'));
    await tester.pump();
    expect(find.textContaining('Still working'), findsNothing);
    await tester.pump(const Duration(seconds: 16));
    expect(find.textContaining('Still working'), findsOneWidget);
    expect(find.textContaining('cancelling is not available'), findsOneWidget);
    notifier.connectGate!.complete();
    await tester.pump(const Duration(milliseconds: 300));
    // Anteprima: annulla per chiudere il flusso.
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('quota WebDAV dichiarata ed esaurita con testo neutro', (
    tester,
  ) async {
    final notifier = await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        username: 'mario.rossi',
        webdavHost: 'cloud.example.com',
        webdavFolder: 'Note',
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: true,
        storageUsageBytes: 1024,
        storageQuotaBytes: 4096,
      ),
    );
    expect(
      find.textContaining('Storage used: 1.0 KB / 4.0 KB'),
      findsOneWidget,
    );
    notifier.debugSetState(notifier.state.copyWith(quotaExceeded: true));
    await tester.pump();
    expect(
      find.textContaining('declared by your cloud is full'),
      findsOneWidget,
    );
    expect(find.textContaining('administrator'), findsNothing);
  });

  testWidgets('disconnect backend: dialog danger prima del logout', (
    tester,
  ) async {
    final notifier = await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.backend,
        serverUrl: 'https://sync.example.com',
        username: 'mario.rossi',
        isAuthenticated: true,
        isOnline: true,
      ),
    );
    await tester.ensureVisible(find.text('Disconnect'));
    await tester.pump();
    await tester.tap(find.text('Disconnect'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Disconnect from the Scripta server?'), findsOneWidget);
    expect(notifier.logoutCalls, 0);
    final confirm = tester.widget<FilledButton>(
      find.ancestor(
        of: find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Disconnect'),
        ),
        matching: find.byType(FilledButton),
      ),
    );
    expect(confirm.style?.backgroundColor?.resolve({}), isNotNull);
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(notifier.logoutCalls, 0);
    await tester.tap(find.text('Disconnect'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Disconnect'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(notifier.logoutCalls, 1);
  });

  testWidgets('320dp textScale 1.3: niente overflow, target 48', (
    tester,
  ) async {
    final notifier = await _pumpSection(
      tester,
      surfaceSize: const Size(320, 1200),
      textScale: 1.3,
      config: SyncConfig(
        transport: SyncTransport.webdav,
        username: 'mario.rossi.molto.lungo',
        webdavHost: 'cloud.example.com',
        webdavFolder: 'Note',
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: true,
        storageUsageBytes: 1024,
        storageQuotaBytes: 4096,
        lastSyncTime: DateTime(2027, 1, 1, 12, 30),
        syncOnInactivity: true,
        inactivitySeconds: 120,
      ),
    );
    notifier.fakePendingFullResync = const FullResyncConfirmation(
      notesToDelete: 1,
      cleanNotes: 2,
      foldersToDelete: 1,
      cleanFolders: 2,
      attachmentsToDelete: 1,
      cleanAttachments: 2,
    );
    notifier.debugSetState(notifier.state.copyWith(isOnline: true));
    await tester.pump();
    expect(tester.takeException(), isNull);
    // Full resync: liveRegion + target.
    expect(find.text('Keep local data'), findsOneWidget);
    for (final label in ['Keep local data', 'Apply and delete']) {
      final finder = find.ancestor(
        of: find.text(label),
        matching: find.byWidgetPredicate(
          (w) => w is TextButton || w is FilledButton,
        ),
      );
      expect(tester.getSize(finder.first).height, greaterThanOrEqualTo(48));
    }
    await tester.ensureVisible(find.text('Sync Now'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    final syncNow = find.ancestor(
      of: find.text('Sync Now'),
      matching: find.byType(FilledButton),
    );
    expect(tester.getSize(syncNow).height, greaterThanOrEqualTo(48));
    await tester.ensureVisible(find.textContaining('Inactivity Interval'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('Delete positioning data'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    final deleteOrdering = find.ancestor(
      of: find.text('Delete positioning data'),
      matching: find.byType(TextButton),
    );
    expect(tester.getSize(deleteOrdering).height, greaterThanOrEqualTo(48));
  });

  testWidgets('AnimatedSwitcher: form in uscita fuori dalla semantica', (
    tester,
  ) async {
    await _pumpSection(tester);
    await tester.tap(find.text('WebDAV'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      find.byWidgetPredicate((w) => w is ExcludeSemantics && w.excluding),
      findsWidgets,
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Your cloud address'), findsOneWidget);
    expect(find.text('Backend Server URL'), findsNothing);
  });

  testWidgets(
    'avviso LAN connesso da webdavIsUnencryptedHttp, non da serverUrl',
    (tester) async {
    final notifier = await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        serverUrl: 'http://192.168.1.10',
        username: 'mario.rossi',
        webdavHost: '192.168.1.10',
        webdavFolder: 'Note',
          webdavIsUnencryptedHttp: false,
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: false,
      ),
    );
    expect(
      find.text('Unencrypted connection on the local network or VPN'),
      findsNothing,
    );
    notifier.debugSetState(
        notifier.state.copyWith(serverUrl: '', webdavIsUnencryptedHttp: true),
    );
    await tester.pump();
    expect(
      find.text('Unencrypted connection on the local network or VPN'),
      findsOneWidget,
    );
    },
  );

  testWidgets('card connect-error tipizzato localizzato senza grezzo', (
    tester,
  ) async {
    await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        isAuthenticated: false,
        quotaKnown: false,
        lastSyncMessage: 'testo grezzo italiano',
        lastSyncMessageKind: SyncMessageKind.error,
        lastError: 'testo grezzo italiano',
        webdavConnectError: WebDavConnectError.manifestMissingWithFiles,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('manifest is missing'), findsOneWidget);
    expect(find.textContaining('testo grezzo'), findsNothing);
  });

  testWidgets('credenziali memory-only: avviso persistente da connesso', (
    tester,
  ) async {
    await _pumpSection(
      tester,
      memoryOnlyCredentials: true,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        username: 'mario.rossi',
        webdavHost: 'cloud.example.com',
        webdavFolder: 'Note',
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: false,
      ),
    );
    expect(find.textContaining('kept in memory only'), findsOneWidget);
  });

  testWidgets('320dp textScale 1.3: selettore, form e dialog senza overflow', (
    tester,
  ) async {
    await _pumpSection(
      tester,
      surfaceSize: const Size(320, 1200),
      textScale: 1.3,
    );
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'https://cloud.example.com');
    await tester.enterText(fields.at(1), 'mario.rossi');
    await tester.enterText(fields.at(2), 'app-password');
    final cta = find.ancestor(
      of: find.text('Connect and sync'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pumpAndSettle();
    await tester.tap(cta);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  testWidgets('warning tipizzato: motivo in stato, niente inferenza', (
    tester,
  ) async {
    final notifier = await _pumpSection(
      tester,
      memoryOnlyCredentials: true,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        username: 'mario.rossi',
        webdavHost: 'cloud.example.com',
        webdavFolder: 'Note',
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: false,
        lastSyncMessageKind: SyncMessageKind.warning,
        lastSyncMessageReason: SyncMessageReason.pending,
      ),
    );
    // Pending dalla card; memory-only dalla riga persistente: due
    // avvisi diversi, nessuno inferito dall'altro.
    expect(find.textContaining('some items still pending'), findsOneWidget);
    expect(find.textContaining('kept in memory only'), findsOneWidget);

    notifier.debugSetState(
      notifier.state.copyWith(
        lastSyncMessageReason: () => SyncMessageReason.memoryOnly,
      ),
    );
    await tester.pump();
    // Stesso avviso in card e riga: una sola volta.
    expect(find.textContaining('kept in memory only'), findsOneWidget);
    expect(find.textContaining('some items still pending'), findsNothing);

    notifier.debugSetState(
      notifier.state.copyWith(
        isAuthenticated: false,
        lastSyncMessageReason: () => SyncMessageReason.cancelled,
      ),
    );
    await tester.pump();
    expect(
      find.textContaining('Connection cancelled: local data kept'),
      findsOneWidget,
    );
  });

  testWidgets('quotaExceeded: riquadro anche senza quota nota, no duplicato', (
    tester,
  ) async {
    await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        username: 'mario.rossi',
        webdavHost: 'cloud.example.com',
        webdavFolder: 'Note',
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: false,
        quotaExceeded: true,
        lastSyncMessageKind: SyncMessageKind.warning,
        lastSyncMessageReason: SyncMessageReason.quota,
      ),
    );
    expect(find.text('Sync suspended'), findsOneWidget);
    expect(
      find.textContaining('declared by your cloud is full'),
      findsOneWidget,
    );
    // La card non ripete l'avviso quota del riquadro.
    expect(
      find.textContaining('storage space exhausted in the cloud folder'),
      findsNothing,
    );
  });

  testWidgets('quota parziale: solo disponibile o solo uso, mai inventata', (
    tester,
  ) async {
    final notifier = await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        username: 'mario.rossi',
        webdavHost: 'cloud.example.com',
        webdavFolder: 'Note',
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: true,
        quotaUsageKnown: false,
        quotaTotalKnown: false,
        storageAvailableBytes: 4096,
      ),
    );
    expect(find.textContaining('available: 4.0 KB'), findsOneWidget);
    expect(find.textContaining('0 B /'), findsNothing);

    notifier.debugSetState(
      notifier.state.copyWith(
        quotaUsageKnown: true,
        storageUsageBytes: 1024,
        storageAvailableBytes: () => null,
      ),
    );
    await tester.pump();
    expect(find.textContaining('used: 1.0 KB'), findsOneWidget);
    expect(find.textContaining('/ 1.0 KB'), findsNothing);
  });

  testWidgets('backend: card localizzata da motivo, niente grezzo', (
    tester,
  ) async {
    final notifier = await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.backend,
        serverUrl: 'https://sync.example.com',
        username: 'mario.rossi',
        isAuthenticated: true,
        isOnline: true,
        lastSyncMessage: 'testo grezzo italiano',
        lastSyncMessageKind: SyncMessageKind.error,
        lastSyncMessageReason: SyncMessageReason.auth,
        lastError: 'testo grezzo italiano',
      ),
    );
    expect(find.textContaining('Session expired'), findsOneWidget);
    expect(find.textContaining('testo grezzo'), findsNothing);

    notifier.debugSetState(
      notifier.state.copyWith(
        lastSyncMessageKind: () => SyncMessageKind.warning,
        lastSyncMessageReason: () => SyncMessageReason.fullResyncKept,
      ),
    );
    await tester.pump();
    expect(
      find.textContaining('Sync suspended: local data kept'),
      findsOneWidget,
    );
  });

  testWidgets('card: permesso LAN negato e URL invalido tipizzati', (
    tester,
  ) async {
    final notifier = await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.backend,
        serverUrl: 'http://192.168.1.10:8080',
        username: 'mario.rossi',
        isAuthenticated: true,
        isOnline: false,
        lastSyncMessageKind: SyncMessageKind.error,
        lastSyncMessageReason: SyncMessageReason.localNetworkPermission,
      ),
    );
    expect(find.textContaining('Local network access denied'), findsOneWidget);
    expect(find.textContaining('Unable to connect'), findsNothing);

    notifier.debugSetState(
      notifier.state.copyWith(
        lastSyncMessageReason: () => SyncMessageReason.invalidUrl,
        lastError: () =>
            'Insecure URL: use https:// (http is allowed only for '
            'localhost or a private local network)',
      ),
    );
    await tester.pump();
    expect(find.textContaining('Insecure URL'), findsOneWidget);
    expect(find.textContaining('server error'), findsNothing);
  });

  testWidgets(
    'dialog credenziali: cartella effettiva ultimo segmento; username path validato pre-dialog',
    (tester) async {
      final notifier = await _pumpSection(tester);
      await tester.tap(find.text('WebDAV'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final fields = find.byType(TextField);
      await tester.enterText(
        fields.at(0),
        'https://cloud.example.com/remote.php/dav/files/mario.rossi/Archivio/NoteFinali',
      );
      await tester.enterText(fields.at(1), 'mario.rossi');
      await tester.enterText(fields.at(2), 'app-password');
      final cta = find.ancestor(
        of: find.text('Connect and sync'),
        matching: find.byType(FilledButton),
      );
      await tester.ensureVisible(cta);
      await tester.pumpAndSettle();
      await tester.tap(cta);
      await tester.pump(const Duration(milliseconds: 300));
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(
          of: dialog,
          matching: find.textContaining('NoteFinali'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.textContaining('Archivio')),
        findsNothing,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pump(const Duration(milliseconds: 300));

      // Username nel path diverso dal campo: errore locale, nessun dialog.
      await tester.enterText(
        fields.at(0),
        'https://cloud.example.com/remote.php/dav/files/altro/NoteFinali',
      );
      await tester.ensureVisible(cta);
      await tester.pumpAndSettle();
      await tester.tap(cta);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining('Enter a valid username'), findsOneWidget);
      expect(notifier.connectCalls, 0);
    },
  );

  testWidgets('dialog credenziali URL generico preciso: entrambe le cartelle', (
    tester,
  ) async {
    await _pumpSection(tester);
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final fields = find.byType(TextField);
    await tester.enterText(
      fields.at(0),
      'https://cloud.example.com/dav/NotePrecise',
    );
    await tester.enterText(fields.at(1), 'mario.rossi');
    await tester.enterText(fields.at(2), 'app-password');
    final cta = find.ancestor(
      of: find.text('Connect and sync'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pumpAndSettle();
    await tester.tap(cta);
    await tester.pump(const Duration(milliseconds: 300));
    final dialog = find.byType(AlertDialog);
    // Cartella precisa candidata e cartella richiesta dichiarate
    // entrambe prima dell'invio credenziali.
    expect(
      find.descendant(
        of: dialog,
        matching: find.textContaining('NotePrecise / Scripta'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('timer attesa sospeso durante dialog anteprima', (tester) async {
    final notifier = await _pumpSection(tester);
    notifier.connectGateAfterPreview = Completer<void>();
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'https://cloud.example.com');
    await tester.enterText(fields.at(1), 'mario.rossi');
    await tester.enterText(fields.at(2), 'app-password');
    final cta = find.ancestor(
      of: find.text('Connect and sync'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pumpAndSettle();
    await tester.tap(cta);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Send and check'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('First sync preview'), findsOneWidget);
    // Dialog aperto oltre i 15 s: l'attesa lunga non deve scattare.
    await tester.pump(const Duration(seconds: 20));
    expect(find.textContaining('Still working'), findsNothing);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Connect and sync'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 14));
    expect(find.textContaining('Still working'), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    expect(find.textContaining('Still working'), findsOneWidget);
    notifier.connectGateAfterPreview!.complete();
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets(
    'mismatch startup: messaggio sincronizzazione sospesa, non annullamento',
    (tester) async {
      await _pumpSection(
        tester,
        config: const SyncConfig(
          transport: SyncTransport.webdav,
          username: 'mario.rossi',
          webdavHost: 'cloud.example.com',
          webdavFolder: 'Note',
          isAuthenticated: false,
          webdavConnectError:
              WebDavConnectError.accountSwitchConfirmationRequired,
        ),
      );
      expect(
        find.textContaining(
          'Sync paused: the saved account does not match the local data. '
          'Reconnect to confirm.',
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining('Connection cancelled: local data kept'),
        findsNothing,
      );
    },
  );

  // --- Recupero stato + busy (batch 5) -------------------------------

  SyncConfig recoveryConfig() => const SyncConfig(
    transport: SyncTransport.webdav,
    username: 'mario.rossi',
    webdavHost: 'cloud.example.com',
    webdavFolder: 'Note',
    isAuthenticated: true,
    isOnline: true,
    quotaKnown: false,
    webdavConnectError: WebDavConnectError.remoteStateRegressed,
    lastSyncMessageKind: SyncMessageKind.error,
  );

  testWidgets(
    'blocco regressione: causa, box recupero, annullo non tocca nulla',
    (tester) async {
      final notifier = await _pumpSection(tester, config: recoveryConfig());

      expect(
        find.textContaining('Sync suspended to protect your data'),
        findsOneWidget,
      );
      expect(find.text('Recover sync state'), findsOneWidget);
      final action = find.text('Reset sync state and retry');
      expect(action, findsOneWidget);

      await tester.ensureVisible(action);
      await tester.pump();
      await tester.tap(action);
      await tester.pump(const Duration(milliseconds: 300));

      // Dialog dichiara ambito e rischi.
      expect(find.text('Reset the local sync state?'), findsOneWidget);
      expect(
        find.textContaining('Only the sync state stored on this device'),
        findsOneWidget,
      );
      expect(
        find.textContaining('conflict copies may be created'),
        findsOneWidget,
      );
      expect(
        find.textContaining('deleted elsewhere may reappear'),
        findsOneWidget,
      );

      await tester.tap(find.text('Cancel'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(notifier.resetStateCalls, 0);
      // Box ancora presente, pulsante di nuovo premibile.
      expect(find.text('Reset sync state and retry'), findsOneWidget);
      final button = tester.widget<FilledButton>(
        find.ancestor(
          of: find.text('Reset sync state and retry'),
          matching: find.byType(FilledButton),
        ),
      );
      expect(button.onPressed, isNotNull);
    },
  );

  testWidgets('recupero confermato: busy blocca doppi tap, poi successo', (
    tester,
  ) async {
      final notifier = await _pumpSection(tester, config: recoveryConfig());
      notifier.resetStateGate = Completer<void>();

      final action = find.text('Reset sync state and retry');
      await tester.ensureVisible(action);
      await tester.pump();
      await tester.tap(action);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Reset sync state'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(notifier.resetStateCalls, 1);

      // Durante il recupero: spinner, azione e disconnect disabilitati.
      expect(find.byType(CircularProgressIndicator), findsWidgets);
      final disconnect = tester.widget<TextButton>(
        find.ancestor(
          of: find.text('Disconnect'),
          matching: find.byType(TextButton),
        ),
      );
      expect(disconnect.onPressed, isNull);

      notifier.resetStateGate!.complete();
      await tester.pump(const Duration(milliseconds: 300));
      expect(notifier.resetStateCalls, 1);
      // Box sparito (errore azzerato dal fake), snackbar successo.
      expect(find.text('Recover sync state'), findsNothing);
    expect(find.textContaining('Synchronization completed'), findsWidgets);
      await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('recupero con eccezione: busy rilasciato, riprovabile', (
    tester,
  ) async {
    final notifier = await _pumpSection(tester, config: recoveryConfig());
    notifier.resetStateThrows = true;

    final action = find.text('Reset sync state and retry');
    await tester.ensureVisible(action);
    await tester.pump();
    await tester.tap(action);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Reset sync state'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(notifier.resetStateCalls, 1);
    final button = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('Reset sync state and retry'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(button.onPressed, isNotNull);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('disconnect con eccezione: busy rilasciato', (tester) async {
    final notifier = await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        username: 'mario.rossi',
        webdavHost: 'cloud.example.com',
        webdavFolder: 'Note',
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: false,
      ),
    );
    notifier.disconnectThrows = true;
    await tester.ensureVisible(find.text('Disconnect'));
    await tester.pump();
    await tester.tap(find.text('Disconnect'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Disconnect'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(notifier.disconnectCalls, 1);
    expect(find.textContaining('Disconnect failed'), findsOneWidget);
    final button = tester.widget<TextButton>(
      find.ancestor(
        of: find.text('Disconnect'),
        matching: find.byType(TextButton),
      ),
    );
    expect(button.onPressed, isNotNull);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('connect con eccezione: busy rilasciato, campi conservati', (
    tester,
  ) async {
    final notifier = await _pumpSection(tester);
    notifier.connectThrows = true;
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
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Send and check'));
    await tester.pump(const Duration(milliseconds: 300));

    expect(notifier.connectCalls, 1);
    // Busy rilasciato: CTA di nuovo premibile, campi intatti.
    final button = tester.widget<FilledButton>(cta);
    expect(button.onPressed, isNotNull);
    final texts = tester
        .widgetList<TextField>(find.byType(TextField))
        .map((f) => f.controller?.text)
        .toList();
    expect(texts, contains('https://cloud.example.com'));
    expect(texts, contains('mario.rossi'));
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('busy incrociati: reset blocca full-resync e Sync Now, '
      'accept blocca recupero e Sync Now', (tester) async {
      final notifier = await _pumpSection(tester, config: recoveryConfig());
      notifier.fakePendingFullResync = const FullResyncConfirmation(
        notesToDelete: 1,
        cleanNotes: 2,
        foldersToDelete: 0,
        cleanFolders: 0,
        attachmentsToDelete: 0,
        cleanAttachments: 0,
      );
      notifier.debugSetState(recoveryConfig());
      await tester.pump();

      bool enabled(String label, Type type) {
        final button = tester.widget<ButtonStyleButton>(
          find.ancestor(of: find.text(label), matching: find.byType(type)),
        );
        return button.onPressed != null;
      }

      // Reset in corso: accept/dismiss full-resync e Sync Now spenti.
      notifier.resetStateGate = Completer<void>();
      final resetAction = find.text('Reset sync state and retry');
      await tester.ensureVisible(resetAction);
      await tester.pump();
      await tester.tap(resetAction);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Reset sync state'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(notifier.resetStateCalls, 1);
      expect(enabled('Keep local data', TextButton), isFalse);
      expect(enabled('Apply and delete', FilledButton), isFalse);
      expect(enabled('Sync Now', FilledButton), isFalse);
      notifier.resetStateGate!.complete();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(seconds: 5));
      expect(enabled('Keep local data', TextButton), isTrue);
      expect(enabled('Apply and delete', FilledButton), isTrue);
      expect(enabled('Sync Now', FilledButton), isTrue);
      expect(notifier.triggerSyncCalls, 0);

      // Accept in corso: recupero, dismiss e Sync Now spenti.
      notifier.debugSetState(recoveryConfig());
      await tester.pump();
      notifier.acceptFullResyncGate = Completer<void>();
      final apply = find.text('Apply and delete');
      await tester.ensureVisible(apply);
      await tester.pump();
      await tester.tap(apply);
      await tester.pump(const Duration(milliseconds: 300));
      expect(notifier.acceptFullResyncCalls, 1);
      expect(enabled('Reset sync state and retry', FilledButton), isFalse);
      expect(enabled('Keep local data', TextButton), isFalse);
      expect(enabled('Sync Now', FilledButton), isFalse);
      notifier.acceptFullResyncGate!.complete();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(seconds: 5));
      expect(enabled('Reset sync state and retry', FilledButton), isTrue);
      expect(enabled('Sync Now', FilledButton), isTrue);
      expect(notifier.dismissFullResyncCalls, 0);
      expect(notifier.triggerSyncCalls, 0);
  });

  // --- Busy backend + semantica + l10n + reduce-motion (batch finale) ---

  Future<void> fillBackendForm(WidgetTester tester) async {
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'https://backend.example.com');
    await tester.enterText(fields.at(1), 'mario.rossi');
    await tester.enterText(fields.at(2), 'password');
    await tester.pump();
  }

  testWidgets('login backend in corso: campi, selettore, occhio e CTA '
      'disabilitati, niente doppi tap', (tester) async {
    final notifier = await _pumpSection(tester);
    notifier.loginGate = Completer<void>();
    await fillBackendForm(tester);

    final cta = find.ancestor(
      of: find.text('Login / Connect to Server'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pump();
    expect(tester.getSize(cta).height, greaterThanOrEqualTo(48));
    await tester.tap(cta);
    await tester.pump();
    expect(notifier.loginCalls, 1);

    final fields = tester.widgetList<TextField>(find.byType(TextField));
    expect(fields.every((f) => f.enabled == false), isTrue);
    final segmented = tester.widget<SegmentedButton<SyncTransport>>(
      find.byType(SegmentedButton<SyncTransport>),
    );
    expect(segmented.onSelectionChanged, isNull);
    final eye = find.byType(IconButton);
    expect(tester.widget<IconButton>(eye).onPressed, isNull);
    expect(tester.getSize(eye).height, greaterThanOrEqualTo(48));
    // A busy la CTA si etichetta Syncing: la si ritrova da lì.
    final busyCta = find.ancestor(
      of: find.text('Syncing...'),
      matching: find.byType(FilledButton),
    );
    expect(tester.widget<FilledButton>(busyCta).onPressed, isNull);

    // Secondo tap sulla CTA disabilitata: nessun secondo login.
    await tester.tap(busyCta, warnIfMissed: false);
    await tester.pump();
    expect(notifier.loginCalls, 1);

    notifier.loginGate!.complete();
    await tester.pump(const Duration(milliseconds: 300));
    expect(notifier.loginCalls, 1);
    expect(find.text('Disconnect'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('login backend con eccezione: busy rilasciato, riprovabile', (
    tester,
  ) async {
    final notifier = await _pumpSection(tester);
    notifier.loginThrows = true;
    await fillBackendForm(tester);

    final cta = find.ancestor(
      of: find.text('Login / Connect to Server'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pump();
    await tester.tap(cta);
    await tester.pump(const Duration(milliseconds: 300));

    expect(notifier.loginCalls, 1);
    expect(tester.widget<FilledButton>(cta).onPressed, isNotNull);
    final fields = tester.widgetList<TextField>(find.byType(TextField));
    expect(fields.every((f) => f.enabled == true), isTrue);
    final segmented = tester.widget<SegmentedButton<SyncTransport>>(
      find.byType(SegmentedButton<SyncTransport>),
    );
    expect(segmented.onSelectionChanged, isNotNull);
    expect(
      find.text('Synchronization failed (check connection)'),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('sezione espandibile: una sola etichetta semantica, azione tap, '
      'stato espanso, target 48', (tester) async {
    final handle = tester.ensureSemantics();
    await _pumpSection(tester, surfaceSize: const Size(800, 2400));
    await tester.tap(find.text('WebDAV'));
    await tester.pumpAndSettle();

    final title = find.text('Advanced options');
    await tester.ensureVisible(title);
    await tester.pump();
    // Label singola (niente duplicazione label esterna + Text):
    // un solo nodo semantico porta il titolo, come pulsante con
    // azione di espansione e stato collassato/espanso.
    // Il nodo si ritrova dal widget Semantics che dichiara la
    // label: matchesSemantics con label esatta prova che il titolo
    // non è duplicato nel nodo fuso.
    Finder titleSemantics() => find.ancestor(
      of: title,
      matching: find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == 'Advanced options',
      ),
    );

    expect(titleSemantics(), findsOneWidget);
    expect(
      tester.getSemantics(titleSemantics()),
      matchesSemantics(
        label: 'Advanced options',
        isButton: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
        hasFocusAction: true,
        hasTapAction: true,
        hasExpandedState: true,
        isExpanded: false,
      ),
    );
    final row = find.ancestor(of: title, matching: find.byType(InkWell));
    expect(tester.getSize(row).height, greaterThanOrEqualTo(48));

    await tester.tap(title);
    await tester.pump();
    expect(titleSemantics(), findsOneWidget);
    expect(
      tester.getSemantics(titleSemantics()),
      matchesSemantics(
        label: 'Advanced options',
        isButton: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
        hasFocusAction: true,
        hasTapAction: true,
        hasExpandedState: true,
        isExpanded: true,
      ),
    );
    expect(find.text('Folder name'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('sezione espandibile a busy: semantica disabilitata, '
      'niente tap, colori attenuati', (tester) async {
    final handle = tester.ensureSemantics();
    await _pumpSection(
      tester,
      surfaceSize: const Size(800, 2400),
      config: const SyncConfig(isSyncing: true),
    );
    await tester.tap(find.text('WebDAV'));
    // Niente pumpAndSettle: a busy lo spinner anima in continuo.
    // Due frame oltre i 200ms dello switcher: a opacità 0 la
    // semantica del form in entrata è ancora nascosta.
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    final title = find.text('Advanced options');
    await tester.ensureVisible(title);
    await tester.pump();
    final titleSemantics = find.ancestor(
      of: title,
      matching: find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == 'Advanced options',
      ),
    );
    expect(titleSemantics, findsOneWidget);
    expect(
      tester.getSemantics(titleSemantics),
      matchesSemantics(
        label: 'Advanced options',
        isButton: true,
        hasEnabledState: true,
        isEnabled: false,
        hasTapAction: false,
        hasExpandedState: true,
        isExpanded: false,
      ),
    );
    // Colori attenuati rispetto al primary pieno dell'abilitato.
    final theme = Theme.of(tester.element(title));
    final text = tester.widget<Text>(title);
    expect(text.style?.color, isNot(theme.colorScheme.primary));
    expect(text.style?.color?.a, lessThan(1));

    await tester.tap(title, warnIfMissed: false);
    await tester.pump();
    expect(find.text('Folder name'), findsNothing);
    handle.dispose();
  });

  testWidgets('reset ordering in corso: switch disabilitato, esito '
      'coerente, toggle riattivabile dopo', (tester) async {
    final notifier = await _pumpSection(
      tester,
      surfaceSize: const Size(800, 2400),
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        username: 'mario.rossi',
        webdavHost: 'cloud.example.com',
        webdavFolder: 'Note',
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: false,
      ),
    );
    notifier.resetOrderingGate = Completer<void>();

    Finder orderingSwitch() => find.ancestor(
      of: find.text('Sync ordering'),
      matching: find.byType(SwitchListTile),
    );
    await tester.ensureVisible(orderingSwitch());
    await tester.pump();
    expect(
      tester.widget<SwitchListTile>(orderingSwitch()).onChanged,
      isNotNull,
    );

    final deleteOrdering = find.text('Delete positioning data');
    await tester.ensureVisible(deleteOrdering);
    await tester.pump();
    await tester.tap(deleteOrdering);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Delete data'));
    await tester.pump();
    expect(notifier.resetOrderingCalls, 1);

    // Durante il reset lo switch non è azionabile.
    expect(tester.widget<SwitchListTile>(orderingSwitch()).onChanged, isNull);
    await tester.tap(orderingSwitch(), warnIfMissed: false);
    await tester.pump();
    expect(notifier.setSyncOrderingCalls, 0);
    expect(tester.widget<SwitchListTile>(orderingSwitch()).value, isTrue);

    notifier.resetOrderingGate!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Positioning data deleted'), findsOneWidget);
    expect(
      tester.widget<SwitchListTile>(orderingSwitch()).onChanged,
      isNotNull,
    );
    await tester.pump(const Duration(seconds: 5));
  });

  for (final c in [
    (
      locale: const Locale('it'),
      backend: 'Server Scripta',
      login: 'Login / Connetti al Server',
      connect: 'Collega e sincronizza',
      help: 'Come creare una password app',
      advanced: 'Opzioni avanzate',
      ordering: 'Sincronizza ordinamento',
      deleteOrdering: 'Elimina dati di posizionamento',
      orderingOff:
          "Riattiva la sincronizzazione dell'ordinamento per eliminare "
          'i dati di posizionamento',
    ),
    (
      locale: const Locale('fr'),
      backend: 'Serveur Scripta',
      login: 'Connexion au serveur',
      connect: 'Connecter et synchroniser',
      help: "Comment créer un mot de passe d'application",
      advanced: 'Options avancées',
      ordering: "Synchroniser l'ordre",
      deleteOrdering: 'Supprimer les données de positionnement',
      orderingOff:
          "Réactivez la synchronisation de l'ordre pour supprimer "
          'les données de positionnement',
    ),
  ]) {
    testWidgets(
      'card e azioni principali in ${c.locale.languageCode}: selettore, '
      'form, espandibili, reset ordering a toggle spento',
      (tester) async {
        await _pumpSection(tester, locale: c.locale);
        expect(find.text(c.backend), findsOneWidget);
        expect(find.text('WebDAV'), findsOneWidget);
        expect(find.text(c.login), findsOneWidget);
        final segmented = find.byType(SegmentedButton<SyncTransport>);
        expect(tester.getSize(segmented).height, greaterThanOrEqualTo(48));

        await tester.tap(find.text('WebDAV'));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(c.connect), findsOneWidget);
        expect(find.text(c.help), findsOneWidget);
        expect(find.text(c.advanced), findsOneWidget);

        // Connesso WebDAV, toggle posizionamento spento: il reset
        // chiede di riattivarlo, senza dialog né chiamata provider.
        final notifier = await _pumpSection(
          tester,
          locale: c.locale,
          config: const SyncConfig(
            transport: SyncTransport.webdav,
            username: 'mario.rossi',
            webdavHost: 'cloud.example.com',
            webdavFolder: 'Note',
            isAuthenticated: true,
            isOnline: true,
            quotaKnown: false,
            syncOrdering: false,
          ),
        );
        expect(find.text(c.ordering), findsOneWidget);
        final deleteOrdering = find.text(c.deleteOrdering);
        await tester.ensureVisible(deleteOrdering);
        await tester.pump();
        final button = find.ancestor(
          of: deleteOrdering,
          matching: find.byType(TextButton),
        );
        expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
        await tester.tap(deleteOrdering);
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text(c.orderingOff), findsOneWidget);
        expect(notifier.resetOrderingCalls, 0);
        await tester.pump(const Duration(seconds: 5));
      },
    );
  }

  // Limite dichiarato: la transizione di showDialog è del framework
  // (DialogRoute, FadeTransition antenata dell'AlertDialog, 150ms) e
  // non è governata dall'override MediaQuery di questo harness né da
  // codice dell'app: non viene asserita. Qui si provano solo le
  // animazioni che l'app controlla davvero.
  testWidgets('senza reduce-motion lo switch form anima (200ms)', (
    tester,
  ) async {
    await _pumpSection(tester);
    expect(
      tester.widget<AnimatedSwitcher>(find.byType(AnimatedSwitcher)).duration,
      const Duration(milliseconds: 200),
    );
  });

  testWidgets('reduce-motion: switch form e sezione espandibile '
      'istantanei', (tester) async {
    await _pumpSection(tester, disableAnimations: true);
    final switcher = tester.widget<AnimatedSwitcher>(
      find.byType(AnimatedSwitcher),
    );
    expect(switcher.duration, Duration.zero);

    await tester.tap(find.text('WebDAV'));
    // Durata zero: un frame per lo switch, uno per smaltire il
    // form in uscita dall'AnimatedSwitcher. Nessuna attesa reale.
    await tester.pump();
    await tester.pump();
    expect(find.text('Your cloud address'), findsOneWidget);
    expect(find.text('Backend Server URL'), findsNothing);

    final advanced = find.text('Advanced options');
    await tester.ensureVisible(advanced);
    await tester.pump();
    await tester.tap(advanced);
    await tester.pump();
    expect(find.text('Folder name'), findsOneWidget);
  });

  testWidgets('anteprima WebDAV http pubblico: avviso rosso, non LAN', (
    tester,
  ) async {
    final notifier = await _pumpSection(
      tester,
      config: const SyncConfig(restrictHttpToLocalNetwork: false),
    );
    // Host IPv6 pubblico nudo (senza parentesi, come da Uri.host):
    // la classificazione anteprima deve ricostruire l'authority.
    notifier.previewOverride = const WebDavConnectPreview(
      host: 'cloud.example.com',
      folder: 'Scripta',
      isUnencryptedHttp: true,
      memoryOnlyCredentials: false,
      localNoteCount: 2,
      remoteNoteCount: 3,
      remoteHasUnknownFiles: false,
      remoteEmpty: false,
      vaultMismatch: false,
      requiresAccountSwitchWipe: false,
    );
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'http://cloud.example.com');
    await tester.enterText(fields.at(1), 'mario.rossi');
    await tester.enterText(fields.at(2), 'app-password');
    await tester.pump();
    // Form: avviso pubblico rosso mentre si digita.
    expect(
      find.text('Unencrypted HTTP: this may be the public internet'),
      findsOneWidget,
    );
    final cta = find.ancestor(
      of: find.text('Connect and sync'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pumpAndSettle();
    await tester.tap(cta);
    await tester.pump(const Duration(milliseconds: 300));
    // Dialog credenziali: stesso avviso rosso (form + dialog).
    expect(find.text('Send credentials to this host?'), findsOneWidget);
    expect(
      find.text('Unencrypted HTTP: this may be the public internet'),
      findsNWidgets(2),
    );
    expect(
      find.text('Unencrypted connection on the local network or VPN'),
      findsNothing,
    );
    await tester.tap(find.text('Send and check'));
    await tester.pump(const Duration(milliseconds: 300));
    // Anteprima: avviso pubblico rosso (form + anteprima).
    expect(find.text('First sync preview'), findsOneWidget);
    expect(
      find.text('Unencrypted HTTP: this may be the public internet'),
      findsNWidgets(2),
    );
    expect(
      find.text('Unencrypted connection on the local network or VPN'),
      findsNothing,
    );
    // Coerenza dialog gravi: Annulla FilledButton autofocus,
    // conferma TextButton (non l'azione primaria).
    final cancel = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('Cancel'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(cancel.autofocus, isTrue);
    expect(
      find.ancestor(
        of: find.text('Connect and sync'),
        matching: find.byType(TextButton),
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('anteprima WebDAV http LAN: avviso ambra, non pubblico', (
    tester,
  ) async {
    final notifier = await _pumpSection(tester);
    notifier.previewOverride = const WebDavConnectPreview(
      host: '192.168.1.10',
      folder: 'Scripta',
      isUnencryptedHttp: true,
      memoryOnlyCredentials: false,
      localNoteCount: 2,
      remoteNoteCount: 3,
      remoteHasUnknownFiles: false,
      remoteEmpty: false,
      vaultMismatch: false,
      requiresAccountSwitchWipe: false,
    );
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'http://192.168.1.10/nextcloud');
    await tester.enterText(fields.at(1), 'mario.rossi');
    await tester.enterText(fields.at(2), 'app-password');
    await tester.pump();
    final cta = find.ancestor(
      of: find.text('Connect and sync'),
      matching: find.byType(FilledButton),
    );
    await tester.ensureVisible(cta);
    await tester.pumpAndSettle();
    await tester.tap(cta);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Send credentials to this host?'), findsOneWidget);
    await tester.tap(find.text('Send and check'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('First sync preview'), findsOneWidget);
    expect(
      find.text('Unencrypted connection on the local network or VPN'),
      findsNWidgets(2),
    );
    expect(
      find.text('Unencrypted HTTP: this may be the public internet'),
      findsNothing,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('card errore WebDAV httpBlockedBySetting nomina il titolo '
      'esatto dello switch', (tester) async {
    await _pumpSection(
      tester,
      config: const SyncConfig(
        transport: SyncTransport.webdav,
        isAuthenticated: true,
        username: 'mario.rossi',
        webdavHost: 'cloud.example.com',
        webdavFolder: 'Scripta',
        webdavIsUnencryptedHttp: true,
        quotaKnown: false,
        lastSyncMessageKind: SyncMessageKind.error,
        lastSyncMessageReason: SyncMessageReason.httpBlockedBySetting,
        webdavConnectError: WebDavConnectError.httpBlockedBySetting,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.textContaining(
        'blocked by the “Block unencrypted HTTP to server names and '
        'public addresses” setting',
      ),
      findsWidgets,
    );
    // Card connessa a restrizione attiva: bloccata dall'impostazione.
    expect(
      find.textContaining(
        'Connection blocked by the “Block unencrypted HTTP to server '
        'names and public addresses” setting',
      ),
      findsOneWidget,
    );
  });
}
