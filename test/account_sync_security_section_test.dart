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
import 'package:scripta/core/theme/app_theme.dart';
import 'package:scripta/core/theme/color_schemes.dart';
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
  _TestSyncNotifier(
    Ref ref,
    SyncApiService api,
    SecureStorageService storage, {
    Future<bool> Function(bool value)? restrictHttpPreferenceWriter,
  }) : super(
         ref,
         api,
         storage,
         syncMetaDao: _MemorySyncMetaDao(),
         restrictHttpPreferenceWriter: restrictHttpPreferenceWriter,
       );

  void debugSetState(SyncConfig config) => state = config;
}

const _switchTitleEn =
    'Block unencrypted HTTP to server names and public addresses';
const _offWarningTitleEn =
    'Protection off: unencrypted HTTP to the public internet allowed';
const _hintTitleEn = 'Blocked: http:// to a server name or public address';
const _lanWarningTitleEn = 'Unencrypted connection on the local network or VPN';
const _publicWarningTitleEn =
    'Unencrypted HTTP: this may be the public internet';
const _rejectedTitleEn = 'This address form is always rejected';
const _connectedBlockedTitleEn =
    'Connection blocked by the “Block unencrypted HTTP to server names '
    'and public addresses” setting';
const _disableTitleEn =
    'Allow unencrypted HTTP to server names and public addresses?';
const _disableActionEn = 'Turn off and allow public HTTP';

Future<ProviderContainer> _pumpSection(
  WidgetTester tester, {
  StoredSession? session,
  StoredWebDavCredentials? webDavCredentials,
  List<Uri>? loginRequests,
  Locale locale = const Locale('en'),
  Size? surfaceSize,
  double textScale = 1,
  Future<bool> Function(bool value)? restrictHttpPreferenceWriter,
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
          restrictHttpPreferenceWriter: restrictHttpPreferenceWriter,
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
  // ensureVisible sullo Switch, non sul tile: a textScale alto il
  // tile è più alto della viewport e lo switch resterebbe fuori.
  await tester.ensureVisible(find.byType(Switch).first);
  await tester.pump();
  await tester.tap(find.byType(Switch).first);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

/// La conferma si abilita solo dopo i 5 secondi di attesa
/// obbligata dal primo frame del dialog visibile.
Future<void> _confirmDisable(WidgetTester tester, String action) async {
  await tester.pump(const Duration(seconds: 5));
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
    expect(find.textContaining('public addresses is blocked'), findsOneWidget);
    expect(find.textContaining('numeric private local'), findsOneWidget);
    expect(find.textContaining('nas.home.arpa'), findsOneWidget);
    expect(find.textContaining('nas.ts.net'), findsOneWidget);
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
    expect(find.text(_disableTitleEn), findsOneWidget);
    expect(find.byIcon(Icons.warning_amber_rounded), findsWidgets);
    // Blocchi rossi gravi: chiaro su internet, identità, ambito,
    // reindirizzamento https.
    expect(
      find.text(
        'Credentials, notes and attachments in clear text on the internet',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('password, app password and access token'),
      findsOneWidget,
    );
    expect(find.textContaining('read, copy and change them'), findsOneWidget);
    expect(
      find.textContaining('No guarantee of the server identity'),
      findsOneWidget,
    );
    expect(find.textContaining('impersonate your server'), findsOneWidget);
    expect(
      find.textContaining(
        'Both transports, every address, until you turn it back on',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('every http:// connection, present and future'),
      findsOneWidget,
    );
    expect(find.text('Also worth knowing'), findsOneWidget);
    // Dettaglio secondario attenuato: titolo sezione e blocco
    // reindirizzamento in onSurfaceVariant, a differenza delle
    // conseguenze principali in onSurface.
    final dialogTheme = Theme.of(tester.element(find.byType(AlertDialog)));
    final detailTitle = tester.widget<Text>(find.text('Also worth knowing'));
    expect(detailTitle.style?.color, dialogTheme.colorScheme.onSurfaceVariant);
    final redirectText = tester.widget<Text>(
      find.textContaining('A redirect to https:// does not protect you'),
    );
    final redirectSpans = (redirectText.textSpan! as TextSpan).children!
        .cast<TextSpan>();
    expect(redirectSpans, hasLength(2));
    for (final span in redirectSpans) {
      expect(span.style?.color, dialogTheme.colorScheme.onSurfaceVariant);
    }
    expect(
      find.textContaining('A redirect to https:// does not protect you'),
      findsOneWidget,
    );
    expect(
      find.textContaining('already been sent in clear text'),
      findsOneWidget,
    );
    // Nessun testo falso del vecchio perimetro solo-privati.
    expect(find.textContaining('always forbidden'), findsNothing);
    expect(find.textContaining('Only private/local'), findsNothing);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);

    // Riquadri del dialog senza liveRegion (il dialog annuncia già
    // titolo/contenuto; quattro live in fila sarebbero una raffica).
    final dialogBlockSemantics = tester.getSemantics(
      find.text(
        'Credentials, notes and attachments in clear text on the internet',
      ),
    );
    expect(dialogBlockSemantics.flagsCollection.isLiveRegion, isFalse);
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
        of: find.text('$_disableActionEn (5s)'),
        matching: find.byType(TextButton),
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text(_disableTitleEn), findsNothing);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(find.text(_offWarningTitleEn), findsNothing);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('scripta_restrict_http_to_local_network'), isNull);
  });

  testWidgets('countdown 5s: conferma disabilitata poi abilitata, annulla '
      'immediato, riapertura reset, switch attivo fino a conferma', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final container = await _pumpSection(tester);
    TextButton confirmButton(String label) => tester.widget<TextButton>(
      find.ancestor(of: find.text(label), matching: find.byType(TextButton)),
    );

    await _tapSecuritySwitch(tester);
    // Appena aperto: countdown a 5, conferma disabilitata, switch
    // ancora attivo, annulla già premibile e prominente.
    expect(find.text('$_disableActionEn (5s)'), findsOneWidget);
    expect(confirmButton('$_disableActionEn (5s)').onPressed, isNull);
    expect(
      tester
          .widget<FilledButton>(
            find.ancestor(
              of: find.text('Cancel'),
              matching: find.byType(FilledButton),
            ),
          )
          .onPressed,
      isNotNull,
    );
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    // Etichetta screen reader statica in attesa: niente countdown
    // annunciato ogni secondo.
    final waitLabel = tester
        .getSemantics(find.text('$_disableActionEn (5s)'))
        .label;
    expect(waitLabel, contains('Wait 5 seconds'));
    expect(waitLabel, isNot(contains('(5s)')));
    // Countdown disabilitato leggibile ma inattivo: onSurface
    // attenuato (mutedTextColor), AA in ogni palette — il danger a
    // alpha ridotta scendeva sotto 4.5:1 (Nord/Warm Paper incluse).
    final dialogTheme = Theme.of(tester.element(find.byType(AlertDialog)));
    final disabledColor = confirmButton('$_disableActionEn (5s)')
        .style!
        .foregroundColor!
        .resolve({WidgetState.disabled});
    expect(disabledColor, dialogTheme.mutedTextColor);
    for (final palette in AppThemePalettes.all) {
      final theme = AppTheme.fromPalette(palette);
      final background = theme.colorScheme.surfaceContainerHigh;
      final foreground = Color.alphaBlend(theme.mutedTextColor, background);
      final lighter =
          foreground.computeLuminance() > background.computeLuminance()
          ? foreground
          : background;
      final darker = identical(lighter, foreground) ? background : foreground;
      final ratio =
          (lighter.computeLuminance() + 0.05) /
          (darker.computeLuminance() + 0.05);
      expect(ratio, greaterThanOrEqualTo(4.5), reason: palette.id);
    }
    // Nessun annuncio di prontezza in attesa.
    expect(
      find.bySemanticsLabel(
        'Wait finished: Turn off and allow public HTTP is now available.',
      ),
      findsNothing,
    );

    // Toccare la conferma disabilitata non fa nulla.
    await tester.tap(find.text('$_disableActionEn (5s)'));
    await tester.pump();
    expect(find.text(_disableTitleEn), findsOneWidget);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);

    // A ~4,9s dall'apertura è ancora disabilitata (1s residuo),
    // etichetta semantica invariata.
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('$_disableActionEn (1s)'), findsOneWidget);
    expect(confirmButton('$_disableActionEn (1s)').onPressed, isNull);
    expect(
      tester.getSemantics(find.text('$_disableActionEn (1s)')).label,
      waitLabel,
    );
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(
      find.bySemanticsLabel(
        'Wait finished: Turn off and allow public HTTP is now available.',
      ),
      findsNothing,
    );

    // Oltre i 5s dal primo frame: abilitata, countdown sparito,
    // switch ancora
    // attivo finché non si conferma davvero.
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(_disableActionEn), findsOneWidget);
    expect(confirmButton(_disableActionEn).onPressed, isNotNull);
    expect(
      tester.getSemantics(find.text(_disableActionEn)).label,
      contains(_disableActionEn),
    );
    // Unico annuncio allo scadere: una sola liveRegion con il
    // messaggio di prontezza, senza ripetizioni col tempo.
    final readyAnnouncement = find.bySemanticsLabel(
      'Wait finished: Turn off and allow public HTTP is now available.',
    );
    expect(readyAnnouncement, findsOneWidget);
    expect(
      tester.getSemantics(readyAnnouncement).flagsCollection.isLiveRegion,
      isTrue,
    );
    await tester.pump(const Duration(seconds: 3));
    expect(readyAnnouncement, findsOneWidget);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);

    // Annulla dopo l'attesa: niente cambia. Riapertura: timer da
    // capo a 5, annulla immediato senza attendere.
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);

    await _tapSecuritySwitch(tester);
    expect(find.text('$_disableActionEn (5s)'), findsOneWidget);
    expect(confirmButton('$_disableActionEn (5s)').onPressed, isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(_disableTitleEn), findsNothing);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('scripta_restrict_http_to_local_network'), isNull);

    // Terza apertura: attesa completa e conferma disattiva.
    await _tapSecuritySwitch(tester);
    expect(confirmButton('$_disableActionEn (5s)').onPressed, isNull);
    await _confirmDisable(tester, _disableActionEn);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);
    expect(prefs.getBool('scripta_restrict_http_to_local_network'), isFalse);
    semantics.dispose();
  });

  testWidgets('conferma disattiva e persiste, riattivazione immediata senza '
      'dialog/snackbar, seconda disattivazione chiede di nuovo', (
    tester,
  ) async {
    final container = await _pumpSection(tester);

    await _tapSecuritySwitch(tester);
    await _confirmDisable(tester, _disableActionEn);

    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('scripta_restrict_http_to_local_network'), isFalse);
    expect(find.textContaining('public internet'), findsWidgets);
    expect(find.byIcon(Icons.gpp_bad_outlined), findsWidgets);
    expect(find.text(_offWarningTitleEn), findsOneWidget);
    // Riquadro rosso persistente senza liveRegion: il sottotitolo
    // dello switch annuncia già la conseguenza, niente doppia
    // annunciazione; il testo resta leggibile in ordine.
    final warningSemantics = tester.getSemantics(find.text(_offWarningTitleEn));
    expect(warningSemantics.flagsCollection.isLiveRegion, isFalse);

    // Riattivazione: immediata, nessun dialog, nessuno snackbar.
    await _tapSecuritySwitch(tester);
    expect(find.text(_disableTitleEn), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(prefs.getBool('scripta_restrict_http_to_local_network'), isTrue);
    expect(find.text(_offWarningTitleEn), findsNothing);
    expect(find.byIcon(Icons.shield_outlined), findsOneWidget);

    // Seconda disattivazione: dialog di nuovo.
    await _tapSecuritySwitch(tester);
    expect(find.text(_disableTitleEn), findsOneWidget);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    await _confirmDisable(tester, _disableActionEn);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);
    expect(find.text(_offWarningTitleEn), findsOneWidget);
  });

  testWidgets(
    'form backend: hint rosso con blocco attivo, avviso pubblico rosso '
    'a blocco spento, conferma rossa prima del login',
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

      // Spegnendo la protezione l'hint bloccato diventa avviso
      // pubblico rosso (nome non classificabile: possibile internet
      // pubblico), mai il falso avviso LAN ambra.
      await _tapSecuritySwitch(tester);
      await _confirmDisable(tester, _disableActionEn);
      await tester.ensureVisible(fields.at(0));
      await tester.pump();
      expect(find.text(_hintTitleEn), findsNothing);
      expect(find.text(_lanWarningTitleEn), findsNothing);
      expect(find.text(_publicWarningTitleEn), findsOneWidget);

      // Login: conferma rossa esplicita prima di inviare credenziali,
      // Annulla prominente con autofocus.
      final connectButton = find.text('Login / Connect to Server');
      await tester.ensureVisible(connectButton);
      await tester.pump();
      await tester.tap(connectButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Connect anyway'), findsOneWidget);
      // Form + dialog di conferma.
      expect(find.text(_publicWarningTitleEn), findsNWidgets(2));
      final cancel = tester.widget<FilledButton>(
        find.ancestor(
          of: find.text('Cancel'),
          matching: find.byType(FilledButton),
        ),
      );
      expect(cancel.autofocus, isTrue);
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
    'spento avviso pubblico rosso e conferma credenziali rossa',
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
      expect(find.textContaining(_switchTitleEn), findsWidgets);
      expect(find.text('Send credentials to this host?'), findsNothing);

      // Blocco spento: avviso pubblico rosso nel form e nel dialog
      // credenziali, mai il falso avviso LAN.
      await _tapSecuritySwitch(tester);
      await _confirmDisable(tester, _disableActionEn);
      await tester.ensureVisible(fields.at(0));
      await tester.pump();
      expect(find.text(_hintTitleEn), findsNothing);
      expect(find.text(_lanWarningTitleEn), findsNothing);
      expect(find.text(_publicWarningTitleEn), findsOneWidget);

      await tester.ensureVisible(connectButton);
      await tester.pump();
      await tester.tap(connectButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Send credentials to this host?'), findsOneWidget);
      // Form + dialog credenziali.
      expect(find.text(_publicWarningTitleEn), findsNWidgets(2));
      final cancel = tester.widget<FilledButton>(
        find.ancestor(
          of: find.text('Cancel'),
          matching: find.byType(FilledButton),
        ),
      );
      expect(cancel.autofocus, isTrue);
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Send credentials to this host?'), findsNothing);
    },
  );

  testWidgets('card connesso backend http nome a restrizione attiva: '
      'bloccata dall\'impostazione, non avviso LAN', (tester) async {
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
    expect(find.text(_connectedBlockedTitleEn), findsOneWidget);
    expect(find.text(_lanWarningTitleEn), findsNothing);
    expect(find.text(_publicWarningTitleEn), findsNothing);
    container.dispose();
  });

  testWidgets('card connesso WebDAV http nome: bloccata a restrizione '
      'attiva, pubblica rossa a spenta, ricalcolo flag nel setter', (
    tester,
  ) async {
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
    expect(find.text(_connectedBlockedTitleEn), findsOneWidget);
    expect(find.text(_lanWarningTitleEn), findsNothing);

    // Flag calcolato male/a restrizione attiva: il setter lo ricalcola
    // dalla connessione esistente quando il toggle cambia.
    notifier.debugSetState(
      notifier.state.copyWith(webdavIsUnencryptedHttp: false),
    );
    await tester.pump();
    expect(find.text(_connectedBlockedTitleEn), findsNothing);

    await _tapSecuritySwitch(tester);
    await _confirmDisable(tester, _disableActionEn);
    expect(container.read(syncProvider).webdavIsUnencryptedHttp, isTrue);
    expect(find.text(_publicWarningTitleEn), findsOneWidget);
    expect(find.text(_lanWarningTitleEn), findsNothing);

    // Riattivando la restrizione la card dice bloccata
    // dall'impostazione, con il titolo esatto dello switch.
    await _tapSecuritySwitch(tester);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(container.read(syncProvider).webdavIsUnencryptedHttp, isTrue);
    expect(find.text(_connectedBlockedTitleEn), findsOneWidget);
    expect(find.text(_publicWarningTitleEn), findsNothing);
  });

  testWidgets('IT: titolo switch e azione dialog esatti', (tester) async {
    await _pumpSection(tester, locale: const Locale('it'));
    expect(find.text('SICUREZZA'), findsOneWidget);
    expect(
      find.text(
        'Blocca HTTP non cifrato verso nomi di server e indirizzi pubblici',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('indirizzi pubblici è bloccato'),
      findsOneWidget,
    );
    await _tapSecuritySwitch(tester);
    expect(
      find.text(
        'Consentire HTTP non cifrato verso nomi di server e indirizzi '
        'pubblici?',
      ),
      findsOneWidget,
    );
    expect(
      find.text('Disattiva e permetti HTTP pubblico (5 s)'),
      findsOneWidget,
    );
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
      find.text(
        'Bloquer HTTP non chiffré vers les noms de serveur et les adresses '
        'publiques',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('Internet public'), findsWidgets);
    expect(
      find.text(
        'Protection désactivée : HTTP non chiffré vers Internet public '
        'autorisé',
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
    // La conseguenza dello stato spento è annunciata con lo switch.
    expect(switchSemantics.label, contains('adresses publiques'));
    expect(switchSemantics.label, contains('sur Internet'));
    expect(switchSemantics.label, contains('en clair'));

    // Riattiva, poi riapri il dialog a 320dp/1.3: scorrevole,
    // azioni 48dp, nessun overflow.
    await _tapSecuritySwitch(tester);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    await _tapSecuritySwitch(tester);
    expect(
      find.text(
        'Autoriser HTTP non chiffré vers les noms de serveur et les '
        'adresses publiques ?',
      ),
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
        of: find.text('Désactiver et autoriser HTTP public (5 s)'),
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

  test('l10n EN/IT/FR: titolo switch esatto, errori lo nominano, nessun '
      'testo falso sempre-vietato/solo-privati', () {
    const titles = {
      'en': 'Block unencrypted HTTP to server names and public addresses',
      'it':
          'Blocca HTTP non cifrato verso nomi di server e indirizzi '
          'pubblici',
      'fr':
          'Bloquer HTTP non chiffré vers les noms de serveur et les '
          'adresses publiques',
    };
    const falseFragments = [
      'always forbidden',
      'remains forbidden',
      'sempre vietato',
      'resta vietato',
      'toujours interdit',
      'reste interdit',
      'only if it resolves exclusively',
      'solo se risolve esclusivamente',
      'ne résout pas uniquement',
      'does not resolve exclusively',
      'non risolve esclusivamente',
      'http:// is allowed only',
      'http:// è ammesso solo',
      'http n’est autorisé que',
      "http n'est autorisé que",
    ];
    for (final entry in titles.entries) {
      final l10n = lookupAppLocalizations(Locale(entry.key));
      expect(l10n.blockUnencryptedHttpTitle, entry.value);
      // Ogni errore/hint/bloccato nomina il titolo esatto stessa locale.
      for (final text in [
        l10n.httpBlockedBySettingHintMessage,
        l10n.connectedHttpBlockedTitle,
        l10n.syncErrorHttpBlockedBySetting,
        l10n.webdav_connect_error_httpBlockedBySetting,
        l10n.syncErrorUrlInsecure,
        l10n.webdavAddressInsecure,
      ]) {
        expect(text, contains(entry.value), reason: '${entry.key}: $text');
      }
      // Sottotitoli: on blocca nomi+pubblici, off permette internet
      // pubblico per entrambi i trasporti.
      expect(l10n.blockUnencryptedHttpOnDesc, contains('WebDAV'));
      expect(l10n.blockUnencryptedHttpOnDesc, contains('.home.arpa'));
      expect(l10n.blockUnencryptedHttpOnDesc, contains('.ts.net'));
      // Forma ambigua: rifiutata sempre, anche a switch spento, in
      // ogni locale; mai un invito a spegnere lo switch.
      expect(l10n.httpAmbiguousFormTitle, isNotEmpty);
      expect(l10n.httpAmbiguousFormMessage, contains('3232235521'));
      expect(l10n.httpAmbiguousFormMessage, contains('192.168.001.1'));
      expect(l10n.blockUnencryptedHttpOffDesc, contains('WebDAV'));
      final all = [
        l10n.blockUnencryptedHttpOnDesc,
        l10n.blockUnencryptedHttpOffDesc,
        l10n.blockUnencryptedHttpOffWarningTitle,
        l10n.blockUnencryptedHttpOffWarningMessage,
        l10n.blockUnencryptedHttpDisableTitle,
        l10n.blockUnencryptedHttpDisableClearTextTitle,
        l10n.blockUnencryptedHttpDisableClearTextMessage,
        l10n.blockUnencryptedHttpDisableImpersonationTitle,
        l10n.blockUnencryptedHttpDisableImpersonationMessage,
        l10n.blockUnencryptedHttpDisableScopeTitle,
        l10n.blockUnencryptedHttpDisableScopeMessage,
        l10n.blockUnencryptedHttpDisableRedirectTitle,
        l10n.blockUnencryptedHttpDisableRedirectMessage,
        l10n.blockUnencryptedHttpDisableDetailTitle,
        l10n.blockUnencryptedHttpDisableAction,
        l10n.blockUnencryptedHttpDisableActionWait(5),
        l10n.blockUnencryptedHttpDisableWaitSemantics,
        l10n.blockUnencryptedHttpDisableReadySemantics,
        l10n.httpBlockedBySettingHintTitle,
        l10n.httpBlockedBySettingHintMessage,
        l10n.connectedHttpBlockedTitle,
        l10n.connectedHttpBlockedMessage,
        l10n.publicHttpWarningTitle,
        l10n.publicHttpWarningMessage,
        l10n.webdavPublicHttpWarningTitle,
        l10n.webdavPublicHttpWarningMessage,
        l10n.syncErrorHttpBlockedBySetting,
        l10n.webdav_connect_error_httpBlockedBySetting,
        l10n.syncErrorUrlInsecure,
        l10n.webdavAddressInsecure,
        l10n.syncErrorUrlScheme,
        l10n.webdavAddressInvalid,
      ].join('\n');
      for (final fragment in falseFragments) {
        expect(all, isNot(contains(fragment)), reason: entry.key);
      }
    }
    expect(
      lookupAppLocalizations(const Locale('en')).httpAmbiguousFormMessage,
      contains('even with the security setting off'),
    );
    expect(
      lookupAppLocalizations(const Locale('it')).httpAmbiguousFormMessage,
      contains('anche con l\'impostazione di sicurezza disattivata'),
    );
    expect(
      lookupAppLocalizations(const Locale('fr')).httpAmbiguousFormMessage,
      contains('même avec le réglage de sécurité désactivé'),
    );
    // Titolo dettaglio secondario coerente nelle tre lingue.
    expect(
      lookupAppLocalizations(const Locale('it'))
          .blockUnencryptedHttpDisableDetailTitle,
      'Da sapere inoltre',
    );
    expect(
      lookupAppLocalizations(const Locale('en'))
          .blockUnencryptedHttpDisableDetailTitle,
      'Also worth knowing',
    );
    expect(
      lookupAppLocalizations(const Locale('fr'))
          .blockUnencryptedHttpDisableDetailTitle,
      'À savoir également',
    );
    // Azione dialog IT dichiarata per effetto, esatta.
    expect(
      lookupAppLocalizations(const Locale('it'))
          .blockUnencryptedHttpDisableAction,
      'Disattiva e permetti HTTP pubblico',
    );
  });

  testWidgets('matrice form backend a restrizione attiva: LAN ambra, '
      'nome/IP pubblico bloccato, https/loopback niente', (tester) async {
    await _pumpSection(tester);
    final field = find.byType(TextField).first;
    Future<void> check(String url, String? title) async {
      await tester.enterText(field, url);
      await tester.pump();
      for (final t in [
        _lanWarningTitleEn,
        _publicWarningTitleEn,
        _hintTitleEn,
        _rejectedTitleEn,
      ]) {
        expect(
          find.text(t),
          t == title ? findsOneWidget : findsNothing,
          reason: '$url -> $t',
        );
      }
    }

    await check('http://192.168.1.10:8080', _lanWarningTitleEn);
    await check('http://nas.local:8080', _lanWarningTitleEn);
    await check('http://100.100.1.2:8080', _lanWarningTitleEn);
    // Ambiguo a restrizione attiva: forma rifiutata sempre, mai
    // hint "bloccato" che suggerisce di spegnere lo switch.
    await check('http://3232235521:8080', _rejectedTitleEn);
    await check('http://192.168.001.1:8080', _rejectedTitleEn);
    expect(
      find.textContaining('even with the security setting off'),
      findsOneWidget,
    );
    await check('http://8.8.8.8:8080', _hintTitleEn);
    await check('http://nas.home:8080', _hintTitleEn);
    await check('http://[2606:4700:4700::1111]:8080', _hintTitleEn);
    await check('https://8.8.8.8:8443', null);
    await check('http://127.0.0.1:8080', null);
    await check('http://localhost:8080', null);
    // L'hint nomina il titolo esatto dello switch.
    await tester.enterText(field, 'http://8.8.8.8:8080');
    await tester.pump();
    expect(find.textContaining('“$_switchTitleEn”'), findsOneWidget);
  });

  testWidgets('matrice form backend+WebDAV a restrizione spenta: '
      'nome/IP pubblico rosso, LAN ambra, https/loopback niente', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'scripta_sync_on_launch': false,
      'scripta_restrict_http_to_local_network': false,
    });
    await _pumpSection(tester);
    // Riquadro rosso persistente da spento.
    expect(find.text(_offWarningTitleEn), findsOneWidget);
    final field = find.byType(TextField).first;
    Future<void> check(String url, String? title) async {
      await tester.enterText(field, url);
      await tester.pump();
      for (final t in [
        _lanWarningTitleEn,
        _publicWarningTitleEn,
        _hintTitleEn,
        _rejectedTitleEn,
      ]) {
        expect(
          find.text(t),
          t == title ? findsOneWidget : findsNothing,
          reason: '$url -> $t',
        );
      }
    }

    // Ambiguo a restrizione spenta: rifiutato sempre, mai avviso
    // pubblico come se fosse ammesso.
    await check('http://3232235521:8080', _rejectedTitleEn);
    await check('http://192.168.001.1:8080', _rejectedTitleEn);
    await check('http://8.8.8.8:8080', _publicWarningTitleEn);
    await check('http://nas.home:8080', _publicWarningTitleEn);
    await check('http://[2606:4700:4700::1111]:8080', _publicWarningTitleEn);
    await check('http://192.168.1.10:8080', _lanWarningTitleEn);
    await check('https://nas.home:8443', null);
    await check('http://127.0.0.1:8080', null);

    // Stessa matrice nel form WebDAV, IP pubblico numerico incluso.
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final webDavField = find.byType(TextField).first;
    await tester.enterText(webDavField, 'http://8.8.8.8/nextcloud');
    await tester.pump();
    expect(find.text(_publicWarningTitleEn), findsOneWidget);
    expect(
      find.textContaining('app password, notes and attachments'),
      findsOneWidget,
    );
    await tester.enterText(webDavField, 'http://192.168.1.10/nextcloud');
    await tester.pump();
    expect(find.text(_lanWarningTitleEn), findsOneWidget);
    expect(find.text(_publicWarningTitleEn), findsNothing);
    await tester.enterText(webDavField, 'https://cloud.example.com');
    await tester.pump();
    expect(find.text(_lanWarningTitleEn), findsNothing);
    expect(find.text(_publicWarningTitleEn), findsNothing);
    // Ambiguo WebDAV a restrizione spenta: forma rifiutata sempre.
    await tester.enterText(webDavField, 'http://3232235521/nextcloud');
    await tester.pump();
    expect(find.text(_rejectedTitleEn), findsOneWidget);
    expect(find.text(_publicWarningTitleEn), findsNothing);
    await tester.enterText(webDavField, 'http://192.168.001.1/nextcloud');
    await tester.pump();
    expect(find.text(_rejectedTitleEn), findsOneWidget);
    expect(find.text(_lanWarningTitleEn), findsNothing);
  });

  testWidgets('matrice form WebDAV a restrizione attiva: IP pubblico '
      'bloccato, LAN ambra', (tester) async {
    await _pumpSection(tester);
    await tester.tap(find.text('WebDAV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final field = find.byType(TextField).first;
    await tester.enterText(field, 'http://8.8.8.8/nextcloud');
    await tester.pump();
    expect(find.text(_hintTitleEn), findsOneWidget);
    expect(find.text(_publicWarningTitleEn), findsNothing);
    await tester.enterText(field, 'http://192.168.1.10/nextcloud');
    await tester.pump();
    expect(find.text(_lanWarningTitleEn), findsOneWidget);
    expect(find.text(_hintTitleEn), findsNothing);
    // Ambiguo WebDAV a restrizione attiva: mai hint "bloccato".
    await tester.enterText(field, 'http://3232235521/nextcloud');
    await tester.pump();
    expect(find.text(_rejectedTitleEn), findsOneWidget);
    expect(find.text(_hintTitleEn), findsNothing);
    await tester.enterText(field, 'http://192.168.001.1/nextcloud');
    await tester.pump();
    expect(find.text(_rejectedTitleEn), findsOneWidget);
    expect(find.text(_lanWarningTitleEn), findsNothing);
  });

  testWidgets('card connesso backend IP pubblico a restrizione spenta: '
      'avviso pubblico rosso', (tester) async {
    SharedPreferences.setMockInitialValues({
      'scripta_sync_on_launch': false,
      'scripta_restrict_http_to_local_network': false,
    });
    final container = await _pumpSection(
      tester,
      session: const StoredSession(
        token: 'token',
        refreshToken: 'refresh',
        serverUrl: 'http://8.8.8.8:8080',
        username: 'mario.rossi',
        userId: 'user-1',
      ),
    );
    expect(container.read(syncProvider).isAuthenticated, isTrue);
    expect(find.text(_publicWarningTitleEn), findsOneWidget);
    expect(find.text(_lanWarningTitleEn), findsNothing);
    expect(find.text(_connectedBlockedTitleEn), findsNothing);
    // Lascia scadere i retry del checkConnection iniziale.
    await tester.pump(const Duration(seconds: 10));
    container.dispose();
  });

  testWidgets('errore card httpBlockedBySetting nomina il titolo esatto '
      'dello switch', (tester) async {
    final container = await _pumpSection(tester);
    final notifier = container.read(syncProvider.notifier) as _TestSyncNotifier;
    notifier.debugSetState(
      const SyncConfig(
        serverUrl: 'https://sync.example.com',
        username: 'mario.rossi',
        isAuthenticated: true,
        isOnline: true,
        lastSyncMessageKind: SyncMessageKind.error,
        lastSyncMessageReason: SyncMessageReason.httpBlockedBySetting,
      ),
    );
    await tester.pump();
    expect(
      find.textContaining(
        'Connection blocked: http:// to a server name or public address '
        'is blocked by the “$_switchTitleEn” setting',
      ),
      findsOneWidget,
    );
  });

  testWidgets('riquadro rosso persistente: titolo/testo onSurface, '
      'niente 12px', (tester) async {
    SharedPreferences.setMockInitialValues({
      'scripta_sync_on_launch': false,
      'scripta_restrict_http_to_local_network': false,
    });
    await _pumpSection(tester);
    final title = tester.widget<Text>(find.text(_offWarningTitleEn));
    final theme = Theme.of(tester.element(find.text(_offWarningTitleEn)));
    expect(title.style?.color, theme.colorScheme.onSurface);
    expect(title.style?.fontSize, greaterThanOrEqualTo(14));
    final message = tester.widget<Text>(
      find.textContaining('can travel in clear text over the internet'),
    );
    expect(message.style?.color, theme.colorScheme.onSurface);
    expect(message.style?.fontSize, greaterThanOrEqualTo(14));
  });

  testWidgets('FR 320dp textScale 2.0: switch, riquadro e dialog senza '
      'overflow, target 48dp, annulla autofocus', (tester) async {
    SharedPreferences.setMockInitialValues({
      'scripta_sync_on_launch': false,
      'scripta_restrict_http_to_local_network': false,
    });
    final container = await _pumpSection(
      tester,
      locale: const Locale('fr'),
      surfaceSize: const Size(320, 640),
      textScale: 2,
    );
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);
    expect(tester.takeException(), isNull);

    // Riattiva (immediata), poi riapri il dialog a 2.0.
    await _tapSecuritySwitch(tester);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    await _tapSecuritySwitch(tester);
    expect(
      find.text(
        'Autoriser HTTP non chiffré vers les noms de serveur et les '
        'adresses publiques ?',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    final cancel = find.ancestor(
      of: find.text('Annuler'),
      matching: find.byType(FilledButton),
    );
    final confirm = find.ancestor(
      of: find.text('Désactiver et autoriser HTTP public (5 s)'),
      matching: find.byType(TextButton),
    );
    expect(tester.widget<FilledButton>(cancel).autofocus, isTrue);
    expect(tester.getSize(cancel).height, greaterThanOrEqualTo(48));
    expect(tester.getSize(confirm).height, greaterThanOrEqualTo(48));
    expect(tester.takeException(), isNull);

    await tester.ensureVisible(find.text('Annuler'));
    await tester.pump();
    await tester.tap(find.text('Annuler'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
  });

  testWidgets('persistenza disattivazione fallita: errore visibile, '
      'protezione resta attiva', (tester) async {
    final container = await _pumpSection(
      tester,
      restrictHttpPreferenceWriter: (_) async => false,
    );
    await _tapSecuritySwitch(tester);
    await _confirmDisable(tester, _disableActionEn);
    await tester.pump();
    expect(
      find.text(
        'Could not save this change, so the protection stays on. Try again.',
      ),
      findsOneWidget,
    );
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
    expect(find.text(_offWarningTitleEn), findsNothing);
  });

  testWidgets('persistenza riattivazione fallita: errore visibile, '
      'protezione attiva in sessione', (tester) async {
    SharedPreferences.setMockInitialValues({
      'scripta_sync_on_launch': false,
      'scripta_restrict_http_to_local_network': false,
    });
    final container = await _pumpSection(
      tester,
      restrictHttpPreferenceWriter: (_) async => false,
    );
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);
    await _tapSecuritySwitch(tester);
    await tester.pump();
    expect(
      find.textContaining('may revert when the app restarts'),
      findsOneWidget,
    );
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
  });

  testWidgets('dialog disattivazione: doppio tap conferma non chiude '
      'la route sotto, dispose pulito', (tester) async {
    final container = await _pumpSection(tester);
    await _tapSecuritySwitch(tester);
    await tester.pump(const Duration(seconds: 5));
    final confirm = find.text(_disableActionEn);
    await tester.tap(confirm, warnIfMissed: false);
    await tester.tap(confirm, warnIfMissed: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    expect(find.text(_switchTitleEn), findsOneWidget);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isFalse);

    // Riattiva e riapri: annulla con doppio tap durante il countdown.
    await _tapSecuritySwitch(tester);
    await _tapSecuritySwitch(tester);
    expect(find.text(_disableTitleEn), findsOneWidget);
    final cancel = find.text('Cancel');
    await tester.tap(cancel, warnIfMissed: false);
    await tester.tap(cancel, warnIfMissed: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    expect(find.text(_switchTitleEn), findsOneWidget);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
  });

  testWidgets('dialog disattivazione: barrier/back poi tap durante '
      'l\'uscita non chiude la route sotto né conferma', (tester) async {
    final container = await _pumpSection(tester);
    await _tapSecuritySwitch(tester);
    await tester.pump(const Duration(seconds: 5));
    // Handler di tap catturato prima della chiusura: durante
    // l'uscita le azioni restano in albero e un'attivazione
    // (tap/semantica/tastiera) può ancora raggiungerlo anche se la
    // barrier ha già chiuso il dialog senza passare da popOnce.
    final confirmTap = tester
        .widget<TextButton>(
          find.ancestor(
            of: find.text(_disableActionEn),
            matching: find.byType(TextButton),
          ),
        )
        .onPressed!;
    await tester.tapAt(const Offset(10, 10));
    await tester.pump();
    confirmTap();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
    expect(find.text(_disableTitleEn), findsNothing);
    expect(find.text(_switchTitleEn), findsOneWidget);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);

    // Stesso percorso via back di sistema, poi tap su Annulla.
    await _tapSecuritySwitch(tester);
    expect(find.text(_disableTitleEn), findsOneWidget);
    final cancelTap = tester
        .widget<FilledButton>(
          find.ancestor(
            of: find.text('Cancel'),
            matching: find.byType(FilledButton),
          ),
        )
        .onPressed!;
    await tester.binding.handlePopRoute();
    await tester.pump();
    cancelTap();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
    expect(find.text(_disableTitleEn), findsNothing);
    expect(find.text(_switchTitleEn), findsOneWidget);
    expect(container.read(syncProvider).restrictHttpToLocalNetwork, isTrue);
  });
}
