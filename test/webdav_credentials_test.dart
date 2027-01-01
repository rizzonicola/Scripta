import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/constants/app_constants.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestSecureStorage extends FlutterSecureStorage {
  _TestSecureStorage({
    Map<String, String>? data,
    this.writeFails = false,
    this.readFails = false,
    this.deleteFails = false,
  }) : data = data ?? {};

  final Map<String, String> data;
  final bool writeFails;
  final bool readFails;
  final bool deleteFails;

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
        folder: ' /Note/ ',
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
    // fallbackEnabled: true simula Keychain rifiutato; su desktop Linux/
    // Windows vale lo stesso percorso anche con fallback disattivato.
    final failing = _TestSecureStorage(
      writeFails: true,
      readFails: true,
      deleteFails: true,
    );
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
      _TestSecureStorage(readFails: true),
      fallbackEnabled: true,
    );
    expect(await restarted.getWebDavCredentials(), isNull);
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

  test('identityKey normalizza URL ma non il path', () {
    const a = StoredWebDavCredentials(
      url: 'HTTPS://Cloud.Example.com:8443/remote.php/dav/files/Mario/',
      username: ' mario ',
      appPassword: 'x',
    );
    expect(
      a.identityKey,
      'https://cloud.example.com:8443/remote.php/dav/files/Mario|mario',
    );
  });

  test('toString non espone URL, username né password', () {
    final text = _credentials.toString();
    expect(text, isNot(contains('app-password-secret')));
    expect(text, isNot(contains('mario')));
    expect(text, isNot(contains('cloud.example.com')));
  });
}
