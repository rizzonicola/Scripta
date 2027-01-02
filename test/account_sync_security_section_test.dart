import 'dart:convert';
import 'dart:ui' show Tristate;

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
  _MemorySecureStorage({this.session, this.webDavCredentials}) : super(null);

  final StoredSession? session;
  // Mutabile: un test lo popola dopo l'init per non far partire
  // checkConnection reali verso l'host di prova.
  StoredWebDavCredentials? webDavCredentials;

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
  Future<StoredWebDavCredentials?> getWebDavCredentials() async =>
      webDavCredentials;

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

/// Notifier reale con solo un setter di stato per i test: serve a
/// simulare un flag avviso WebDAV calcolato a blocco attivo e
/// verificare il ricalcolo nel setter del toggle.
class _TestSyncNotifier extends SyncNotifier {
  // ignore: use_super_parameters
  _TestSyncNotifier(Ref ref, SyncApiService api, SecureStorageService storage)
    : super(ref, api, storage, syncMetaDao: _MemorySyncMetaDao());

  void debugSetState(SyncConfig config) => state = config;
}

const _switchTitleEn = 'Block unencrypted HTTP to server names';
const _offWarningTitleEn =
    'Protection off: unencrypted HTTP to server names allowed';
const _hintTitleEn = 'Blocked: http:// to a server name';
const _lanWarningTitleEn = 'Unencrypted connection on the local network or VPN';

Future<ProviderContainer> _pumpSection(
  WidgetTester tester, {
  StoredSession? session,
  StoredWebDavCredentials? webDavCredentials,
  List<Uri>? loginRequests,
  Locale locale = const Locale('en'),
  Size? surfaceSize,
  double textScale = 1,
}) async {
  if (surfaceSize != null) {
    tester.view.physicalSize = surfaceSize;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(
        _MemorySecureStorage(
          session: session,
          webDavCredentials: webDavCredentials,
        ),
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
        (ref) => _TestSyncNotifier(
          ref,
          ref.read(syncApiServiceProvider),
          ref.read(secureStorageProvider),
        ),
      ),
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
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: const Scaffold(
          body: SingleChildScrollView(child: AccountSyncSection()),
        ),
      ),
    ),
  );
  await tester.pump();
  await container.read(syncProvider.notifier).initialized;
  await tester.pump();
  return container;
}

/// Lo switch sicurezza è il primo della sezione (prima dei trigger).
Future<void> _tapSecuritySwitch(WidgetTester tester) async {
  final tile = find.ancestor(
    of: find.byType(Switch).first,
    matching: find.byType(SwitchListTile),
  );
  await tester.ensureVisible(tile);
  await tester.pump();
  await tester.tap(find.byType(Switch).first);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _confirmDisable(WidgetTester tester, String action) async {
  await tester.tap(find.text(action));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // Niente sync all'avvio: conta solo la sezione sicurezza.
    SharedPreferences.setMockInitialValues({'scripta_sync_on_launch': false});
  });

  testWidgets('disconnesso: sezione SICUREZZA tra account e trigger, switch '
      'azionabile, annulla non cambia nulla', (tester) async {
    final container = await _pumpSection(tester);

    // Ordine verticale: account, sicurezza, trigger.
    final accountDy = tester.getTopLeft(find.text('SYNCHRONIZATION')).dy;
    final securityDy = tester.getTopLeft(find.text('SECURITY')).dy;
    final triggersDy = tester.getTopLeft(find.text('SYNC TRIGGERS')).dy;
    expect(accountDy, lessThan(securityDy));
    expect(securityDy, lessThan(triggersDy));

    // Default attivo, sottotitolo ON, icona shield, niente riquadro
    // rosso; azionabile da disconnesso a differenza dei trigger.
    expect(find.text(_switchTitleEn), findsOneWidget);
    expect(find.textContaining('is blocked. Use https://'), findsOneWidget);
    expect(find.byIcon(Icons.shield_outlined), findsOneWidget);
    expect(find.text(_offWarningTitleEn), findsNothing);
    final tiles = tester
        .widgetList<SwitchListTile>(find.byType(SwitchListTile))
        .toList();
    expect(tiles.first.value, isTrue);
    expect(tiles.first.onChanged, isNotNull);
    expect(tiles.skip(1).every((tile) => tile.onChanged == null), isTrue);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(container.read(syncProvider).isAuthenticated, isFalse);

    await _tapSecuritySwitch(tester);

    // Dialog ogni volta, switch controllato non ottimistico: finché
    // non si conferma il valore resta attivo.
    expect(
      find.text('Allow unencrypted HTTP to server names?'),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.warning_amber_rounded), findsWidgets);
    expect(
      find.text('Credentials and notes travel unencrypted'),
      findsOneWidget,
    );
    expect(
      find.text('The network can impersonate your server'),
      findsOneWidget,
    );
    expect(find.textContaining('Only private/local addresses'), findsOneWidget);
    expect(find.textContaining('TOCTOU'), findsOneWidget);
    expect(find.textContaining('stays off until'), findsOneWidget);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);

    // Annulla = FilledButton autofocus, conferma = TextButton danger.
    final cancel = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('Cancel'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(cancel.autofocus, isTrue);
    expect(
      find.ancestor(
        of: find.text('Turn off the protection'),
        matching: find.byType(TextButton),
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Allow unencrypted HTTP to server names?'), findsNothing);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(find.text(_offWarningTitleEn), findsNothing);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('scripta_restrict_http_to_local_network'), isNull);
  });

  testWidgets('conferma disattiva e persiste, riattivazione immediata senza '
      'dialog/snackbar, seconda disattivazione chiede di nuovo', (
    tester,
  ) async {
    final container = await _pumpSection(tester);

    await _tapSecuritySwitch(tester);
    await _confirmDisable(tester, 'Turn off the protection');

    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('scripta_restrict_http_to_local_network'), isFalse);
    expect(find.textContaining('is allowed only if'), findsOneWidget);
    expect(find.byIcon(Icons.gpp_bad_outlined), findsWidgets);
    expect(find.text(_offWarningTitleEn), findsOneWidget);
    // Riquadro rosso persistente annunciato (liveRegion).
    final warningSemantics = tester.getSemantics(find.text(_offWarningTitleEn));
    expect(warningSemantics.flagsCollection.isLiveRegion, isTrue);

    // Riattivazione: immediata, nessun dialog, nessuno snackbar.
    await _tapSecuritySwitch(tester);
    expect(find.text('Allow unencrypted HTTP to server names?'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(prefs.getBool('scripta_restrict_http_to_local_network'), isTrue);
    expect(find.text(_offWarningTitleEn), findsNothing);
    expect(find.byIcon(Icons.shield_outlined), findsOneWidget);

    // Seconda disattivazione: dialog di nuovo.
    await _tapSecuritySwitch(tester);
    expect(
      find.text('Allow unencrypted HTTP to server names?'),
      findsOneWidget,
    );
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    await _confirmDisable(tester, 'Turn off the protection');
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);
    expect(find.text(_offWarningTitleEn), findsOneWidget);
  });

  testWidgets(
    'form backend: hint rosso con blocco attivo, avviso ambra a blocco '
    'spento, conferma LAN prima del login',
    (tester) async {
      final loginRequests = <Uri>[];
      await _pumpSection(tester, loginRequests: loginRequests);
      final fields = find.byType(TextField);

      await tester.enterText(fields.at(0), 'http://nas.home:8080');
      await tester.pump();
      expect(find.text(_hintTitleEn), findsOneWidget);
      expect(find.text(_lanWarningTitleEn), findsNothing);

      await tester.enterText(fields.at(0), 'https://nas.home:8443');
      await tester.pump();
      expect(find.text(_hintTitleEn), findsNothing);
      expect(find.text(_lanWarningTitleEn), findsNothing);

      await tester.enterText(fields.at(0), 'http://nas.home:8080');
      await tester.enterText(fields.at(1), 'mario.rossi');
      await tester.enterText(fields.at(2), 'password');
      await tester.pump();
      expect(find.text(_hintTitleEn), findsOneWidget);

      // Spegnendo la protezione l'hint rosso diventa avviso ambra.
      await _tapSecuritySwitch(tester);
      await _confirmDisable(tester, 'Turn off the protection');
      await tester.ensureVisible(fields.at(0));
      await tester.pump();
      expect(find.text(_hintTitleEn), findsNothing);
      expect(find.text(_lanWarningTitleEn), findsOneWidget);

      // Login: conferma LAN esplicita prima di inviare credenziali.
      final connectButton = find.text('Login / Connect to Server');
      await tester.ensureVisible(connectButton);
      await tester.pump();
      await tester.tap(connectButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Connect anyway'), findsOneWidget);
      expect(loginRequests, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Connect anyway'), findsNothing);
      expect(loginRequests, isEmpty);
    },
  );

  testWidgets(
    'form WebDAV: hint rosso e validazione con blocco attivo; a blocco '
    'spento avviso ambra e conferma credenziali con avviso LAN',
    (tester) async {
      await _pumpSection(tester);
      await tester.tap(find.text('WebDAV'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'http://nas.home:8080');
      await tester.enterText(fields.at(1), 'mario.rossi');
      await tester.enterText(fields.at(2), 'app-password');
      await tester.pump();
      expect(find.text(_hintTitleEn), findsOneWidget);
      expect(find.text(_lanWarningTitleEn), findsNothing);

      // Validazione locale: rifiutato prima di dialog/rete.
      final connectButton = find.text('Connect and sync');
      await tester.ensureVisible(connectButton);
      await tester.pump();
      await tester.tap(connectButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('http:// is allowed only'), findsOneWidget);
      expect(find.text('Send credentials to this host?'), findsNothing);

      // Blocco spento: avviso ambra nel form e nel dialog credenziali.
      await _tapSecuritySwitch(tester);
      await _confirmDisable(tester, 'Turn off the protection');
      await tester.ensureVisible(fields.at(0));
      await tester.pump();
      expect(find.text(_hintTitleEn), findsNothing);
      expect(find.text(_lanWarningTitleEn), findsOneWidget);

      await tester.ensureVisible(connectButton);
      await tester.pump();
      await tester.tap(connectButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Send credentials to this host?'), findsOneWidget);
      // Form + dialog credenziali.
      expect(find.text(_lanWarningTitleEn), findsNWidgets(2));
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Send credentials to this host?'), findsNothing);
    },
  );

  testWidgets('card connesso backend http nome: avviso sempre, anche a blocco '
      'attivo', (tester) async {
    final container = await _pumpSection(
      tester,
      session: const StoredSession(
        token: 'token',
        refreshToken: 'refresh',
        serverUrl: 'http://nas.home:8080',
        username: 'mario.rossi',
        userId: 'user-1',
      ),
    );
    expect(container.read(syncProvider).isAuthenticated, isTrue);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(find.text('mario.rossi'), findsOneWidget);
    expect(find.text(_lanWarningTitleEn), findsOneWidget);
    container.dispose();
  });

  testWidgets('card connesso WebDAV http nome: avviso sempre e ricalcolo flag '
      'nel setter del toggle', (tester) async {
    // Init da disconnesso (niente checkConnection reale verso
    // nas.home), poi stato connesso iniettato e credenziali
    // popolate per il ricalcolo nel setter.
    final container = await _pumpSection(tester);
    final notifier = container.read(syncProvider.notifier) as _TestSyncNotifier;
    (container.read(secureStorageProvider) as _MemorySecureStorage)
        .webDavCredentials = const StoredWebDavCredentials(
      url: 'http://nas.home:8080/remote.php/dav/files/mario.rossi',
      username: 'mario.rossi',
      appPassword: 'app-password',
    );
    notifier.debugSetState(
      const SyncConfig(
        transport: SyncTransport.webdav,
        username: 'mario.rossi',
        webdavHost: 'nas.home',
        webdavFolder: 'Scripta',
        webdavIsUnencryptedHttp: true,
        isAuthenticated: true,
        isOnline: true,
        quotaKnown: false,
      ),
    );
    await tester.pump();
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(find.text(_lanWarningTitleEn), findsOneWidget);

    // Flag calcolato male/a blocco attivo: il setter lo ricalcola
    // dalla connessione esistente quando il toggle cambia.
    notifier.debugSetState(
      notifier.state.copyWith(webdavIsUnencryptedHttp: false),
    );
    await tester.pump();
    expect(find.text(_lanWarningTitleEn), findsNothing);

    await _tapSecuritySwitch(tester);
    await _confirmDisable(tester, 'Turn off the protection');
    expect(container.read(syncProvider).webdavIsUnencryptedHttp, isTrue);
    expect(find.text(_lanWarningTitleEn), findsOneWidget);

    // Riattivando il blocco l'avviso sulla connessione resta.
    await _tapSecuritySwitch(tester);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(container.read(syncProvider).webdavIsUnencryptedHttp, isTrue);
    expect(find.text(_lanWarningTitleEn), findsOneWidget);
  });

  testWidgets('IT: titolo switch e azione dialog esatti', (tester) async {
    await _pumpSection(tester, locale: const Locale('it'));
    expect(find.text('SICUREZZA'), findsOneWidget);
    expect(
      find.text('Blocca HTTP non cifrato verso nomi di server'),
      findsOneWidget,
    );
    expect(find.textContaining('nas.casa'), findsWidgets);
    await _tapSecuritySwitch(tester);
    expect(
      find.text('Consentire HTTP non cifrato verso nomi di server?'),
      findsOneWidget,
    );
    expect(find.text('Disattiva la protezione'), findsOneWidget);
    expect(find.text('Annulla'), findsOneWidget);
    await tester.tap(find.text('Annulla'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('FR 320dp textScale 1.3: switch, riquadro rosso e dialog '
      'accessibili senza overflow, target 48dp', (tester) async {
    SharedPreferences.setMockInitialValues({
      'scripta_sync_on_launch': false,
      'scripta_restrict_http_to_local_network': false,
    });
    final semantics = tester.ensureSemantics();
    final container = await _pumpSection(
      tester,
      locale: const Locale('fr'),
      surfaceSize: const Size(320, 640),
      textScale: 1.3,
    );
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);
    expect(find.text('SÉCURITÉ'), findsOneWidget);
    expect(
      find.text('Bloquer HTTP non chiffré vers les noms de serveur'),
      findsOneWidget,
    );
    expect(find.textContaining('nas.maison'), findsWidgets);
    expect(
      find.text(
        'Protection désactivée : HTTP non chiffré vers les noms de '
        'serveur autorisé',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    // Target switch >= 48dp e semantica switch spento con etichetta.
    final tile = find.ancestor(
      of: find.byType(Switch).first,
      matching: find.byType(SwitchListTile),
    );
    await tester.ensureVisible(tile);
    await tester.pump();
    expect(tester.getSize(tile).height, greaterThanOrEqualTo(48));
    final switchSemantics = find.semantics
        .byLabel(RegExp('Bloquer HTTP non chiffré vers les noms de serveur'))
        .evaluate()
        .single
        .getSemanticsData();
    expect(switchSemantics.flagsCollection.isToggled, Tristate.isFalse);
    expect(
      switchSemantics.label,
      contains('Bloquer HTTP non chiffré vers les noms de serveur'),
    );

    // Riattiva, poi riapri il dialog a 320dp/1.3: scorrevole,
    // azioni 48dp, nessun overflow.
    await _tapSecuritySwitch(tester);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    await _tapSecuritySwitch(tester);
    expect(
      find.text('Autoriser HTTP non chiffré vers les noms de serveur ?'),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(SingleChildScrollView),
      ),
      findsOneWidget,
    );
    final cancelSize = tester.getSize(
      find.ancestor(
        of: find.text('Annuler'),
        matching: find.byType(FilledButton),
      ),
    );
    final confirmSize = tester.getSize(
      find.ancestor(
        of: find.text('Désactiver la protection'),
        matching: find.byType(TextButton),
      ),
    );
    expect(cancelSize.height, greaterThanOrEqualTo(48));
    expect(confirmSize.height, greaterThanOrEqualTo(48));
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Annuler'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    semantics.dispose();
  });
}
