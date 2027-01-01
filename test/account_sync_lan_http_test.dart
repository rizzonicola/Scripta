import 'dart:convert';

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
import 'package:scripta/features/sync/providers/sync_provider.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemorySecureStorage extends SecureStorageService {
  _MemorySecureStorage({this.session}) : super(null);

  final StoredSession? session;

  @override
  Future<String?> getAuthToken() async => session?.token;

  @override
  Future<void> saveRefreshToken(String token) async {}

  @override
  Future<String?> getRefreshToken() async => session?.refreshToken;

  @override
  Future<String?> getServerUrl() async => session?.serverUrl;

  @override
  Future<String?> getUsername() async => session?.username;

  @override
  Future<void> clearAuth({bool includeWebDav = true}) async {}

  @override
  Future<StoredSession?> getSession() async => session;

  @override
  Future<void> saveSession(StoredSession session) async {}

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

const _warningTitle = 'Unencrypted connection on the local network or VPN';

StoredSession _session(String serverUrl) => StoredSession(
  token: 'token',
  refreshToken: 'refresh',
  serverUrl: serverUrl,
  username: 'mario.rossi',
  userId: 'user-1',
);

/// Monta la sezione account/sync. L'API è un MockClient: health check
/// sempre OK, login registrato in [loginRequests] e rifiutato con 401
/// (credenziali non valide: nessun retry, esito immediato).
Future<ProviderContainer> _pumpSection(
  WidgetTester tester, {
  StoredSession? session,
  List<Uri>? loginRequests,
}) async {
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(
        _MemorySecureStorage(session: session),
      ),
      syncApiServiceProvider.overrideWithValue(
        SyncApiService(
          MockClient((request) async {
            if (request.url.path.endsWith('/healthz')) {
              return http.Response('ok', 200);
            }
            if (request.url.path.endsWith('/api/v1/auth/login')) {
              loginRequests?.add(request.url);
              return http.Response(
                jsonEncode({'error': 'invalid_credentials'}),
                401,
                headers: {'content-type': 'application/json'},
              );
            }
            return http.Response('not found', 404);
          }),
        ),
      ),
      syncProvider.overrideWith(
        (ref) => SyncNotifier(
          ref,
          ref.read(syncApiServiceProvider),
          ref.read(secureStorageProvider),
          syncMetaDao: _MemorySyncMetaDao(),
        ),
      ),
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
  return container;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // Niente sync all'avvio nei test con sessione già autenticata: conta
    // solo l'avviso persistente, non il traffico di sync.
    SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
  });

  testWidgets('avviso http LAN compare digitando, mai per https o loopback', (
    tester,
  ) async {
    await _pumpSection(tester);
    final serverField = find.byType(TextField).first;

    expect(find.text(_warningTitle), findsNothing);

    await tester.enterText(serverField, 'http://192.168.1.10:8080');
    await tester.pump();
    expect(find.text(_warningTitle), findsOneWidget);

    await tester.enterText(serverField, 'https://192.168.1.10:8443');
    await tester.pump();
    expect(find.text(_warningTitle), findsNothing);

    await tester.enterText(serverField, 'http://localhost:8080');
    await tester.pump();
    expect(find.text(_warningTitle), findsNothing);

    await tester.enterText(serverField, 'http://nas.local:8080');
    await tester.pump();
    expect(find.text(_warningTitle), findsOneWidget);
  });

  testWidgets(
    'connettersi in http LAN chiede conferma; annullare non fa login',
    (tester) async {
      final loginRequests = <Uri>[];
      await _pumpSection(tester, loginRequests: loginRequests);
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'http://192.168.1.10:8080');
      await tester.enterText(fields.at(1), 'mario.rossi');
      await tester.enterText(fields.at(2), 'password');
      await tester.pump();

      final connectButton = find.text('Login / Connect to Server');
      await tester.ensureVisible(connectButton);
      await tester.pump();
      await tester.tap(connectButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Banner nel form + titolo del dialog di conferma.
      expect(find.text(_warningTitle), findsNWidgets(2));
      expect(find.text('Connect anyway'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Dialog chiuso, nessun login tentato: il form è ancora lì.
      expect(find.text('Connect anyway'), findsNothing);
      expect(find.text(_warningTitle), findsOneWidget);
      expect(connectButton, findsOneWidget);
      expect(loginRequests, isEmpty);
    },
  );

  testWidgets(
    'confermare il dialog procede: il login viene tentato sul server LAN',
    (tester) async {
      final loginRequests = <Uri>[];
      await _pumpSection(tester, loginRequests: loginRequests);
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'http://192.168.1.10:8080');
      await tester.enterText(fields.at(1), 'mario.rossi');
      await tester.enterText(fields.at(2), 'password');
      await tester.pump();

      final connectButton = find.text('Login / Connect to Server');
      await tester.ensureVisible(connectButton);
      await tester.pump();
      await tester.tap(connectButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Connect anyway'), findsOneWidget);
      expect(loginRequests, isEmpty);

      await tester.tap(find.text('Connect anyway'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Il login è partito davvero verso il server http LAN (il mock
      // risponde 401, quindi si resta sul form con l'errore).
      expect(loginRequests, hasLength(1));
      expect(loginRequests.single.scheme, 'http');
      expect(loginRequests.single.host, '192.168.1.10');
      expect(loginRequests.single.path, '/api/v1/auth/login');
      expect(find.text('Connect anyway'), findsNothing);
      expect(connectButton, findsOneWidget);
      // Lascia scadere lo SnackBar d'errore.
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets('avviso persistente a connessione già autenticata in http LAN', (
    tester,
  ) async {
    final container = await _pumpSection(
      tester,
      session: _session('http://192.168.1.10:8080'),
    );
    // _init legge la sessione salvata in modo asincrono.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('mario.rossi'), findsOneWidget);
    expect(find.text(_warningTitle), findsOneWidget);
    // Niente form di login: è la vista da già connesso.
    expect(find.byType(TextField), findsNothing);
    // Ferma il watchdog di connettività prima della fine del test.
    container.dispose();
  });

  testWidgets('nessun avviso a connessione già autenticata in https', (
    tester,
  ) async {
    final container = await _pumpSection(
      tester,
      session: _session('https://sync.example.com'),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('mario.rossi'), findsOneWidget);
    expect(find.text(_warningTitle), findsNothing);
    expect(find.byType(TextField), findsNothing);
    container.dispose();
  });
}
