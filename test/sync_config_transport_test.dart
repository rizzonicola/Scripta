import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/features/sync/models/sync_config.dart';

void main() {
  test(
    'default retrocompatibile: backend, quota nota, niente campi WebDAV',
    () {
      const config = SyncConfig();
      expect(config.transport, SyncTransport.backend);
      expect(config.isWebDav, isFalse);
      expect(config.isConnected, isFalse);
      expect(config.webdavFolder, isNull);
      expect(config.webdavHost, isNull);
      expect(config.quotaKnown, isTrue);
    },
  );

  test('config WebDAV connessa con quota non dichiarata', () {
    const config = SyncConfig(
      transport: SyncTransport.webdav,
      username: 'mario',
      webdavFolder: 'Scripta',
      webdavHost: 'cloud.example.com',
      isAuthenticated: true,
      quotaKnown: false,
    );
    expect(config.isWebDav, isTrue);
    expect(config.isConnected, isTrue);
    expect(config.webdavHost, 'cloud.example.com');
    expect(config.quotaKnown, isFalse);
  });

  test('copyWith cambia trasporto e azzera i campi WebDAV', () {
    const config = SyncConfig(
      transport: SyncTransport.webdav,
      webdavFolder: 'Scripta',
      webdavHost: 'cloud.example.com',
      quotaKnown: false,
    );
    final back = config.copyWith(
      transport: SyncTransport.backend,
      webdavFolder: () => null,
      webdavHost: () => null,
      quotaKnown: true,
    );
    expect(back.transport, SyncTransport.backend);
    expect(back.webdavFolder, isNull);
    expect(back.webdavHost, isNull);
    expect(back.quotaKnown, isTrue);
    // copyWith senza argomenti conserva tutto.
    expect(config.copyWith(), config);
  });

  test('uguaglianza e hash includono i nuovi campi', () {
    const a = SyncConfig(transport: SyncTransport.webdav, webdavFolder: 'A');
    const b = SyncConfig(transport: SyncTransport.webdav, webdavFolder: 'A');
    const c = SyncConfig(transport: SyncTransport.webdav, webdavFolder: 'B');
    const d = SyncConfig(webdavFolder: 'A');
    const e = SyncConfig(
      transport: SyncTransport.webdav,
      webdavFolder: 'A',
      quotaKnown: false,
    );
    expect(a, b);
    expect(a.hashCode, b.hashCode);
    expect(a, isNot(c));
    expect(a, isNot(d));
    expect(a, isNot(e));
  });
}
