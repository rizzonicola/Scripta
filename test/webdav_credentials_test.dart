import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/constants/app_constants.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:scripta/core/utils/server_url.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestSecureStorage extends FlutterSecureStorage {
  _TestSecureStorage({
    Map<String, String>? data,
    this.writeFails = false,
    this.readFails = false,
    this.deleteFails = false,
  }) : data = data ?? {};

  final Map<String, String> data;
  bool writeFails;
  bool readFails;
  bool deleteFails;

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (writeFails) throw Exception('secure storage write failed');
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (readFails) throw Exception('secure storage read failed');
    return data[key];
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (deleteFails) throw Exception('secure storage delete failed');
    data.remove(key);
  }
}

const _credentials = StoredWebDavCredentials(
  url: 'https://cloud.example.com/remote.php/dav/files/mario/Scripta',
  username: 'mario',
  appPassword: 'app-password-secret',
  folder: 'Scripta',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  test('saveWebDavCredentials scrive un unico bundle atomico', () async {
    final storage = _TestSecureStorage();
    final service = SecureStorageService.withFallback(
      storage,
      fallbackEnabled: false,
    );

    await service.saveWebDavCredentials(_credentials);

    final loaded = await service.getWebDavCredentials();
    expect(loaded?.url, _credentials.url);
    expect(loaded?.username, 'mario');
    expect(loaded?.appPassword, 'app-password-secret');
    expect(loaded?.folder, 'Scripta');
    expect(storage.data.keys, ['scripta_webdav_v1']);
    expect(service.isWebDavCredentialsMemoryOnly, isFalse);
    // Niente segreti in SharedPreferences, in nessuna chiave.
    for (final key in prefs.getKeys()) {
      expect(prefs.get(key).toString(), isNot(contains('app-password')));
    }
  });

  test('normalizza trim e cartella, rifiuta credenziali incomplete', () async {
    final storage = _TestSecureStorage();
    final service = SecureStorageService.withFallback(
      storage,
      fallbackEnabled: false,
    );

    await service.saveWebDavCredentials(
      const StoredWebDavCredentials(
        url: ' https://cloud.example.com/dav ',
        username: ' mario ',
        appPassword: ' secret ',
        folder: ' Note ',
      ),
    );
    var loaded = await service.getWebDavCredentials();
    expect(loaded?.url, 'https://cloud.example.com/dav');
    expect(loaded?.username, 'mario');
    expect(loaded?.appPassword, 'secret');
    expect(loaded?.folder, 'Note');

    await service.saveWebDavCredentials(
      const StoredWebDavCredentials(
        url: 'https://cloud.example.com/dav',
        username: 'mario',
        appPassword: 'secret',
        folder: '',
      ),
    );
    loaded = await service.getWebDavCredentials();
    expect(loaded?.folder, StoredWebDavCredentials.defaultFolder);

    await expectLater(
      service.saveWebDavCredentials(
        const StoredWebDavCredentials(
          url: 'https://cloud.example.com/dav',
          username: 'mario',
          appPassword: '  ',
        ),
      ),
      throwsArgumentError,
    );
  });

  test('senza storage sicuro resta solo in memoria, mai in chiaro', () async {
    // Scrittura rifiutata ma delete/read funzionanti e nessun vecchio
    // bundle: solo memoria, nessun segnale d'errore.
    final failing = _TestSecureStorage(writeFails: true, readFails: false);
    final service = SecureStorageService.withFallback(
      failing,
      fallbackEnabled: true,
    );

    await service.saveWebDavCredentials(_credentials);

    expect(service.isWebDavCredentialsMemoryOnly, isTrue);
    expect(
      (await service.getWebDavCredentials())?.appPassword,
      'app-password-secret',
    );
    expect(
      prefs.containsKey(
        '${AppConstants.prefSecureFallbackPrefix}scripta_webdav_v1',
      ),
      isFalse,
    );
    for (final key in prefs.getKeys()) {
      expect(prefs.get(key).toString(), isNot(contains('app-password')));
    }

    // Una nuova istanza (riavvio) non ritrova nulla: era solo memoria.
    final restarted = SecureStorageService.withFallback(
      _TestSecureStorage(),
      fallbackEnabled: true,
    );
    expect(await restarted.getWebDavCredentials(), isNull);
  });

  test('save in memoria con vecchio bundle irremovibile segnala', () async {
    // Vecchio bundle persistito, scrittura e delete falliscono: le nuove
    // credenziali sono attive in memoria ma save deve segnalare che le
    // vecchie potrebbero riemergere al riavvio.
    final storage = _TestSecureStorage(
      data: {
        'scripta_webdav_v1':
            '{"v":1,"url":"https://old.example/dav",'
            '"username":"vecchio","app_password":"old-secret",'
            '"folder":"Scripta"}',
      },
      writeFails: true,
      deleteFails: true,
    );
    final service = SecureStorageService.withFallback(
      storage,
      fallbackEnabled: false,
      webDavMemoryFallback: true,
    );

    await expectLater(
      service.saveWebDavCredentials(_credentials),
      throwsStateError,
    );
    expect(service.isWebDavCredentialsMemoryOnly, isTrue);
    expect(
      (await service.getWebDavCredentials())?.username,
      'mario',
      reason: 'in sessione vincono le nuove credenziali in memoria',
    );
  });

  test('clear con bundle persistito e delete fallita propaga', () async {
    // Anche con fallback memoria attivo (desktop senza Secret Service):
    // se un bundle potrebbe essere persistito e la delete fallisce, la
    // disconnessione non deve sembrare riuscita.
    final storage = _TestSecureStorage(
      data: {
        'scripta_webdav_v1':
            '{"v":1,"url":"https://cloud.example.com/dav",'
            '"username":"mario","app_password":"secret","folder":"Scripta"}',
      },
      deleteFails: true,
    );
    final service = SecureStorageService.withFallback(
      storage,
      fallbackEnabled: false,
      webDavMemoryFallback: true,
    );

    await expectLater(service.clearWebDavCredentials(), throwsException);
    expect(storage.data.containsKey('scripta_webdav_v1'), isTrue);
  });

  test('clear solo-memoria mai persistito assorbe errore delete', () async {
    final storage = _TestSecureStorage(writeFails: true);
    final service = SecureStorageService.withFallback(
      storage,
      fallbackEnabled: false,
      webDavMemoryFallback: true,
    );
    await service.saveWebDavCredentials(_credentials);
    expect(service.isWebDavCredentialsMemoryOnly, isTrue);

    storage.deleteFails = true;
    storage.readFails = true;
    await service.clearWebDavCredentials(); // non deve lanciare
    expect(service.isWebDavCredentialsMemoryOnly, isFalse);
  });

  test('senza fallback memoria un errore di scrittura sale', () async {
    final service = SecureStorageService.withFallback(
      _TestSecureStorage(writeFails: true),
      fallbackEnabled: false,
      webDavMemoryFallback: false,
    );
    await expectLater(
      service.saveWebDavCredentials(_credentials),
      throwsException,
    );
    expect(service.isWebDavCredentialsMemoryOnly, isFalse);
  });

  test('clearWebDavCredentials non tocca la sessione backend', () async {
    final storage = _TestSecureStorage();
    final service = SecureStorageService.withFallback(
      storage,
      fallbackEnabled: false,
    );
    await service.saveSession(
      const StoredSession(
        token: 'jwt',
        refreshToken: 'refresh',
        serverUrl: 'https://notes.example',
        username: 'mario',
        userId: 'u1',
      ),
    );
    await service.saveWebDavCredentials(_credentials);

    await service.clearWebDavCredentials();

    expect(await service.getWebDavCredentials(), isNull);
    expect(storage.data.containsKey('scripta_webdav_v1'), isFalse);
    expect((await service.getSession())?.token, 'jwt');
  });

  test('clearAuth cancella anche il bundle WebDAV', () async {
    final storage = _TestSecureStorage();
    final service = SecureStorageService.withFallback(
      storage,
      fallbackEnabled: false,
    );
    await service.saveWebDavCredentials(_credentials);

    await service.clearAuth();

    expect(await service.getWebDavCredentials(), isNull);
    expect(storage.data.containsKey('scripta_webdav_v1'), isFalse);
  });

  test('bundle corrotto = null, non eccezione', () async {
    final service = SecureStorageService.withFallback(
      _TestSecureStorage(data: {'scripta_webdav_v1': '{broken'}),
      fallbackEnabled: false,
    );
    expect(await service.getWebDavCredentials(), isNull);
  });

  test('identityKey usa la forma canonica cleanServerUrl', () {
    StoredWebDavCredentials creds(String url, [String user = 'mario']) =>
        StoredWebDavCredentials(url: url, username: user, appPassword: 'x');

    // Host maiuscolo, punto finale, porta di default, slash duplicate e
    // finali: stessa identità della forma pulita.
    final clean = creds('https://cloud.example.com/dav/files/mario');
    expect(
      creds('HTTPS://Cloud.Example.com./dav//files/mario/').identityKey,
      clean.identityKey,
    );
    expect(
      creds('https://cloud.example.com:443/dav/files/mario').identityKey,
      clean.identityKey,
    );
    // Path case-sensitive: identità diversa.
    expect(
      creds('https://cloud.example.com/dav/files/Mario').identityKey,
      isNot(clean.identityKey),
    );
    // Delimitatore non ambiguo: coppie diverse non collidono.
    expect(
      creds('https://cloud.example.com/dav', 'a|b').identityKey,
      isNot(creds('https://cloud.example.com/dav|a', 'b').identityKey),
    );
  });

  test('identityKey unifica IPv6 espanso e compresso', () {
    StoredWebDavCredentials creds(String url) =>
        StoredWebDavCredentials(url: url, username: 'mario', appPassword: 'x');
    // cleanServerUrl da solo NON unifica queste forme (verificato): la
    // ricompressione canonica in identityKey sì, parentesi incluse.
    expect(
      creds('https://[2001:0db8:0000:0000:0000:0000:0000:0001]/dav')
          .identityKey,
      creds('https://[2001:db8::1]/dav').identityKey,
    );
    expect(
      creds('https://[2001:db8::2]/dav').identityKey,
      isNot(creds('https://[2001:db8::1]/dav').identityKey),
    );
    expect(
      StoredWebDavCredentials.canonicalIdentityUrl('https://[::1]/dav'),
      'https://[::1]/dav',
    );
  });

  test('userinfo, query e fragment vengono rifiutati, non ripuliti', () async {
    for (final url in [
      'https://mario:secret@cloud.example.com/dav',
      'https://cloud.example.com/dav?token=1',
      'https://cloud.example.com/dav#frag',
    ]) {
      final creds = StoredWebDavCredentials(
        url: url,
        username: 'mario',
        appPassword: 'x',
      );
      expect(() => creds.identityKey, throwsA(isA<ServerUrlException>()));
      final service = SecureStorageService.withFallback(
        _TestSecureStorage(),
        fallbackEnabled: false,
        webDavMemoryFallback: false,
      );
      await expectLater(
        service.saveWebDavCredentials(creds),
        throwsA(isA<ServerUrlException>()),
      );
    }
  });

  test('cartella deve essere un nome singolo valido', () async {
    final service = SecureStorageService.withFallback(
      _TestSecureStorage(),
      fallbackEnabled: false,
      webDavMemoryFallback: false,
    );
    for (final folder in ['..', '.', 'a/b', r'a\b', '/Scripta', 'x' * 101]) {
      await expectLater(
        service.saveWebDavCredentials(
          StoredWebDavCredentials(
            url: 'https://cloud.example.com/dav',
            username: 'mario',
            appPassword: 'secret',
            folder: folder,
          ),
        ),
        throwsArgumentError,
        reason: 'cartella non valida: $folder',
      );
    }
  });

  test('bundle di versione futura rifiutato', () async {
    final service = SecureStorageService.withFallback(
      _TestSecureStorage(
        data: {
          'scripta_webdav_v1':
              '{"v":2,"url":"https://cloud.example.com/dav",'
              '"username":"mario","app_password":"secret","folder":"Scripta"}',
        },
      ),
      fallbackEnabled: false,
      webDavMemoryFallback: false,
    );
    expect(await service.getWebDavCredentials(), isNull);
  });

  test('toString non espone URL, username, cartella né password', () {
    const creds = StoredWebDavCredentials(
      url: 'https://cloud.example.com/dav/files/mario',
      username: 'mario',
      appPassword: 'app-password-secret',
      folder: 'CartellaSegreta',
    );
    final text = creds.toString();
    expect(text, isNot(contains('app-password-secret')));
    expect(text, isNot(contains('mario')));
    expect(text, isNot(contains('cloud.example.com')));
    expect(text, isNot(contains('CartellaSegreta')));
  });
}
