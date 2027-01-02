import 'dart:async';
import 'dart:io' show InternetAddress, SocketException;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/services/local_network_permission_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('io.github.scripta/local_network');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <String>[];
  final resolvedHosts = <String>[];

  /// Resolver di default: indirizzo pubblico, mai rete reale in CI.
  Future<List<InternetAddress>> publicResolver(String host) async {
    resolvedHosts.add(host);
    return [InternetAddress('8.8.8.8')];
  }

  LocalNetworkPermissionService service({
    bool isAndroid = true,
    Duration interactiveTimeout = const Duration(seconds: 120),
    LocalNetworkAddressResolver? resolver,
    Duration resolutionTimeout = const Duration(seconds: 3),
    DateTime Function()? now,
  }) => LocalNetworkPermissionService(
    channel: channel,
    isAndroid: isAndroid,
    interactiveTimeout: interactiveTimeout,
    resolver: resolver ?? publicResolver,
    resolutionTimeout: resolutionTimeout,
    now: now,
  );

  /// Resolver che restituisce sempre [addresses], registrando gli host.
  LocalNetworkAddressResolver resolving(List<String> addresses) {
    return (host) async {
      resolvedHosts.add(host);
      return [for (final address in addresses) InternetAddress(address)];
    };
  }

  void mockNative(Future<Object?> Function(MethodCall call) handler) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return handler(call);
    });
  }

  /// Lato nativo con esiti distinti per controllo e prompt.
  void mockPermission({required bool check, bool request = false}) {
    mockNative(
      (call) async => call.method == 'checkPermission' ? check : request,
    );
  }

  setUp(() {
    calls.clear();
    resolvedHosts.clear();
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'URL LAN interattivo: chiede il permesso e riporta il rifiuto',
    () async {
      mockNative((_) async => false);
      final result = await service().ensureForUrl(
        'http://192.168.1.128:8888/',
        interactive: true,
      );
      expect(result, LocalNetworkPermissionResult.denied);
      expect(calls, ['requestPermission']);
      expect(resolvedHosts, isEmpty, reason: 'già locale: niente DNS');
    },
  );

  test('URL LAN automatico: solo controllo, mai prompt', () async {
    mockNative((_) async => true);
    final result = await service().ensureForUrl(
      'https://192.168.1.128:8888',
      interactive: false,
    );
    expect(result, LocalNetworkPermissionResult.granted);
    expect(calls, ['checkPermission']);
    expect(resolvedHosts, isEmpty);
  });

  test('VPN NetBird e letterali: canale e resolver mai toccati', () async {
    mockNative((_) async => false);
    for (final url in [
      'http://100.126.133.103:8888',
      'https://nas.tail1234.ts.net:8080',
      'https://8.8.8.8',
      'https://[2001:db8::1]',
      'https://localhost:8443',
      'https://127.0.0.1:8443',
      'ftp://nas.casa',
      '',
    ]) {
      expect(
        await service().ensureForUrl(url, interactive: true),
        LocalNetworkPermissionResult.notNeeded,
        reason: url,
      );
    }
    expect(calls, isEmpty);
    expect(resolvedHosts, isEmpty);
  });

  test('.local già locale: prompt diretto, resolver mai chiamato', () async {
    mockNative((_) async => false);
    expect(
      await service().ensureForUrl('https://nas.local:8443', interactive: true),
      LocalNetworkPermissionResult.denied,
    );
    expect(calls, ['requestPermission']);
    expect(resolvedHosts, isEmpty);
  });

  test('non Android: no-op anche in LAN e con hostname da risolvere', () async {
    mockNative((_) async => false);
    for (final url in ['http://192.168.1.128:8888', 'https://nas.casa']) {
      expect(
        await service(isAndroid: false).ensureForUrl(url, interactive: true),
        LocalNetworkPermissionResult.notNeeded,
        reason: url,
      );
    }
    expect(calls, isEmpty);
    expect(resolvedHosts, isEmpty);
  });

  test('canale assente o in errore: non blocca il tentativo', () async {
    // Nessun handler registrato: MissingPluginException.
    expect(
      await service().ensureForUrl(
        'http://192.168.1.128:8888',
        interactive: true,
      ),
      LocalNetworkPermissionResult.notNeeded,
    );
    mockNative((_) async => throw PlatformException(code: 'boom'));
    expect(
      await service().ensureForUrl(
        'http://192.168.1.128:8888',
        interactive: true,
      ),
      LocalNetworkPermissionResult.notNeeded,
    );
  });

  test(
    'prompt interattivo mai risolto: timeout di sicurezza, non blocca',
    () async {
      final never = Completer<Object?>();
      mockNative((_) => never.future);
      final result = await service(
        interactiveTimeout: const Duration(milliseconds: 20),
      ).ensureForUrl('http://192.168.1.128:8888', interactive: true);
      expect(result, LocalNetworkPermissionResult.notNeeded);
      expect(calls, ['requestPermission']);
    },
  );

  group('hostname https risolto via DNS (nas.casa, split-DNS)', () {
    test('interattivo locale: controllo, risoluzione, prompt negato', () async {
      mockPermission(check: false, request: false);
      final result = await service(resolver: resolving(['192.168.1.10']))
          .ensureForUrl('https://nas.casa:8443/dav', interactive: true);
      expect(result, LocalNetworkPermissionResult.denied);
      expect(calls, ['checkPermission', 'requestPermission']);
      expect(resolvedHosts, ['nas.casa']);
    });

    test('interattivo locale: prompt concesso', () async {
      mockPermission(check: false, request: true);
      final result = await service(resolver: resolving(['10.0.0.5']))
          .ensureForUrl('https://nas.casa', interactive: true);
      expect(result, LocalNetworkPermissionResult.granted);
      expect(calls, ['checkPermission', 'requestPermission']);
    });

    test('automatico locale: rifiuto dal solo controllo, mai prompt', () async {
      mockPermission(check: false, request: true);
      final result = await service(resolver: resolving(['172.16.0.5']))
          .ensureForUrl('https://nas.casa', interactive: false);
      expect(result, LocalNetworkPermissionResult.denied);
      expect(calls, ['checkPermission']);
      expect(resolvedHosts, ['nas.casa']);
    });

    test('permesso già concesso: nessuna risoluzione', () async {
      mockPermission(check: true);
      final result = await service(resolver: resolving(['192.168.1.10']))
          .ensureForUrl('https://nas.casa', interactive: true);
      expect(result, LocalNetworkPermissionResult.notNeeded);
      expect(calls, ['checkPermission']);
      expect(resolvedHosts, isEmpty);
    });

    test('pubblico multi-indirizzo (Cloudflare): nessun prompt', () async {
      mockPermission(check: false, request: false);
      final result = await service(
        resolver: resolving([
          '104.16.132.229',
          '104.16.133.229',
          '2606:4700:4700::1111',
        ]),
      ).ensureForUrl('https://scripta-sr.poppi.cc', interactive: true);
      expect(result, LocalNetworkPermissionResult.notNeeded);
      expect(calls, ['checkPermission']);
      expect(resolvedHosts, ['scripta-sr.poppi.cc']);
    });

    test('misto pubblico+privato: basta un locale', () async {
      mockPermission(check: false, request: false);
      final result = await service(
        resolver: resolving(['8.8.8.8', '192.168.1.10']),
      ).ensureForUrl('https://nas.casa', interactive: false);
      expect(result, LocalNetworkPermissionResult.denied);
      expect(calls, ['checkPermission']);
    });

    test('solo CGNAT/loopback: non locale, nessun prompt', () async {
      mockPermission(check: false, request: false);
      for (final addresses in [
        ['100.126.133.103'],
        ['127.0.0.1'],
        ['100.64.0.1', '127.0.0.2', '::1'],
        ['::ffff:100.64.0.1', '::ffff:127.0.0.1'],
      ]) {
        calls.clear();
        final result = await service(resolver: resolving(addresses))
            .ensureForUrl('https://nas.casa', interactive: true);
        expect(
          result,
          LocalNetworkPermissionResult.notNeeded,
          reason: '$addresses',
        );
        expect(calls, ['checkPermission'], reason: '$addresses');
      }
    });

    test('ULA, link-local e IPv4-mapped privati: locali', () async {
      mockPermission(check: false);
      for (final address in [
        'fd00::1',
        'fe80::1',
        '::ffff:192.168.1.10',
        '169.254.1.5',
      ]) {
        final result = await service(resolver: resolving([address]))
            .ensureForUrl('https://nas.casa', interactive: false);
        expect(result, LocalNetworkPermissionResult.denied, reason: address);
      }
      expect(calls, everyElement('checkPermission'));
    });

    test(
      'host normalizzato al resolver: etichetta singola e ambigui',
      () async {
        mockPermission(check: false);
        final svc = service(resolver: resolving(['8.8.8.8']));
        await svc.ensureForUrl('HTTPS://NAS.CASA.', interactive: false);
        await svc.ensureForUrl('https://nas', interactive: false);
        await svc.ensureForUrl('https://3232235521', interactive: false);
        expect(resolvedHosts, ['nas.casa', 'nas', '3232235521']);
      },
    );

    test(
      'http fuori allowlist con restrizione attiva (default): '
      'rifiuto tipizzato, canale e resolver intatti, ogni piattaforma',
      () async {
        mockPermission(check: false, request: false);
        for (final url in [
          'http://nas.casa:8080',
          'http://notes.example.com',
          'http://8.8.8.8:8080',
          'http://[2001:db8::1]:8080',
        ]) {
          for (final isAndroid in [true, false]) {
            expect(
              await service(
                isAndroid: isAndroid,
                resolver: resolving(['192.168.1.10']),
              ).ensureForUrl(url, interactive: true),
              LocalNetworkPermissionResult.httpBlockedBySetting,
              reason: '$url android=$isAndroid',
            );
          }
        }
        expect(calls, isEmpty);
        expect(resolvedHosts, isEmpty);
      },
    );

    test('http fuori allowlist, restrizione spenta: pubblico, misto, '
        'fallito, vuoto, lento procedono (fail-open)', () async {
      mockPermission(check: false, request: false);
      final cases = <LocalNetworkPermissionService>[
        service(resolver: resolving(['8.8.8.8'])),
        service(resolver: resolving(const [])),
        service(
          resolver: (host) async {
            resolvedHosts.add(host);
            throw const SocketException('no dns');
          },
        ),
        service(
          resolutionTimeout: const Duration(milliseconds: 20),
          resolver: (host) async {
            resolvedHosts.add(host);
            await Future<void>.delayed(const Duration(milliseconds: 200));
            return [InternetAddress('192.168.1.10')];
          },
        ),
      ];
      for (final svc in cases) {
        expect(
          await svc.ensureForUrl(
            'http://notes.example.com',
            interactive: true,
            restrictHttpToLocalNetwork: false,
          ),
          LocalNetworkPermissionResult.notNeeded,
        );
      }
      expect(
        calls,
        everyElement('checkPermission'),
        reason: 'mai prompt senza indirizzo locale fisico',
      );
      // IP pubblico numerico: nessuna risoluzione, nessun canale.
      calls.clear();
      resolvedHosts.clear();
      expect(
        await service().ensureForUrl(
          'http://8.8.8.8:8080',
          interactive: true,
          restrictHttpToLocalNetwork: false,
        ),
        LocalNetworkPermissionResult.notNeeded,
      );
      expect(calls, isEmpty);
      expect(resolvedHosts, isEmpty);
      // Non-Android, restrizione spenta: procede senza DNS/canale.
      expect(
        await service(isAndroid: false).ensureForUrl(
          'http://notes.example.com',
          interactive: true,
          restrictHttpToLocalNetwork: false,
        ),
        LocalNetworkPermissionResult.notNeeded,
      );
      expect(calls, isEmpty);
      expect(resolvedHosts, isEmpty);
    });

    test('http nome misto locale+pubblico, restrizione spenta, '
        'permesso negato: interattivo prompt, automatico denied', () async {
      mockPermission(check: false, request: true);
      final svc = service(resolver: resolving(['8.8.8.8', '192.168.1.10']));
      expect(
        await svc.ensureForUrl(
          'http://nas.casa:8080',
          interactive: true,
          restrictHttpToLocalNetwork: false,
        ),
        LocalNetworkPermissionResult.granted,
      );
      expect(calls, ['checkPermission', 'requestPermission']);

      calls.clear();
      expect(
        await svc.ensureForUrl(
          'http://nas.casa:8080',
          interactive: false,
          restrictHttpToLocalNetwork: false,
        ),
        LocalNetworkPermissionResult.denied,
      );
      expect(calls, ['checkPermission'], reason: 'automatico: mai prompt');
    });

    test('http nome solo locale, restrizione spenta: permesso come '
        'https; CGNAT/loopback risolti: nessun prompt', () async {
      mockPermission(check: false, request: true);
      expect(
        await service(resolver: resolving(['192.168.1.10'])).ensureForUrl(
          'http://nas.casa',
          interactive: true,
          restrictHttpToLocalNetwork: false,
        ),
        LocalNetworkPermissionResult.granted,
      );
      expect(calls, ['checkPermission', 'requestPermission']);
      for (final addresses in [
        ['100.64.1.2'],
        ['127.0.0.1'],
        ['100.64.1.2', '::1'],
      ]) {
        calls.clear();
        expect(
          await service(resolver: resolving(addresses)).ensureForUrl(
            'http://nas.casa',
            interactive: true,
            restrictHttpToLocalNetwork: false,
          ),
          LocalNetworkPermissionResult.notNeeded,
          reason: '$addresses',
        );
        expect(calls, ['checkPermission']);
      }
      // Permesso già concesso: nessuna risoluzione.
      mockPermission(check: true);
      resolvedHosts.clear();
      expect(
        await service(resolver: resolving(['192.168.1.10'])).ensureForUrl(
          'http://nas.casa',
          interactive: false,
          restrictHttpToLocalNetwork: false,
        ),
        LocalNetworkPermissionResult.notNeeded,
      );
      expect(resolvedHosts, isEmpty);
    });

    test('resolver in errore o vuoto: fail-open, nessun prompt', () async {
      mockPermission(check: false, request: false);
      final failing = service(
        resolver: (host) async {
          resolvedHosts.add(host);
          throw const SocketException('no dns');
        },
      );
      expect(
        await failing.ensureForUrl('https://nas.casa', interactive: true),
        LocalNetworkPermissionResult.notNeeded,
      );
      final empty = service(resolver: resolving(const []));
      expect(
        await empty.ensureForUrl('https://nas.casa', interactive: true),
        LocalNetworkPermissionResult.notNeeded,
      );
      // Errore sincrono del resolver: stesso fail-open.
      final syncThrow = service(resolver: (host) => throw StateError('boom'));
      expect(
        await syncThrow.ensureForUrl('https://nas.casa', interactive: true),
        LocalNetworkPermissionResult.notNeeded,
      );
      expect(calls, everyElement('checkPermission'));
    });

    test(
      'risoluzione lenta: timeout fail-open, nessun prompt tardivo',
      () async {
        mockPermission(check: false, request: false);
        final late = Completer<List<InternetAddress>>();
        final svc = service(
          resolver: (host) {
            resolvedHosts.add(host);
            return late.future;
          },
          resolutionTimeout: const Duration(milliseconds: 20),
        );
        expect(
          await svc.ensureForUrl('https://nas.casa', interactive: true),
          LocalNetworkPermissionResult.notNeeded,
        );
        // La risoluzione si sblocca dopo, con indirizzo locale: nessun
        // prompt deve partire a posteriori.
        late.complete([InternetAddress('192.168.1.10')]);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(calls, ['checkPermission']);
      },
    );

    test('errore tardivo dopo il timeout: nessun errore non gestito', () async {
      mockPermission(check: false, request: false);
      final late = Completer<List<InternetAddress>>();
      final svc = service(
        resolver: (_) => late.future,
        resolutionTimeout: const Duration(milliseconds: 20),
      );
      expect(
        await svc.ensureForUrl('https://nas.casa', interactive: true),
        LocalNetworkPermissionResult.notNeeded,
      );
      late.completeError(const SocketException('late'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(calls, ['checkPermission']);
    });

    test('controllo in errore o canale assente: nessuna risoluzione', () async {
      // Nessun handler: MissingPluginException sul controllo.
      expect(
        await service(resolver: resolving(['192.168.1.10']))
            .ensureForUrl('https://nas.casa', interactive: true),
        LocalNetworkPermissionResult.notNeeded,
      );
      expect(resolvedHosts, isEmpty);
      mockNative((_) async => throw PlatformException(code: 'boom'));
      expect(
        await service(resolver: resolving(['192.168.1.10']))
            .ensureForUrl('https://nas.casa', interactive: true),
        LocalNetworkPermissionResult.notNeeded,
      );
      expect(resolvedHosts, isEmpty);
      expect(calls, ['checkPermission']);
    });

    test('prompt in errore o mai risolto dopo risoluzione locale: '
        'non blocca', () async {
      mockNative((call) async {
        if (call.method == 'checkPermission') return false;
        throw PlatformException(code: 'boom');
      });
      expect(
        await service(resolver: resolving(['192.168.1.10']))
            .ensureForUrl('https://nas.casa', interactive: true),
        LocalNetworkPermissionResult.notNeeded,
      );
      final never = Completer<Object?>();
      mockNative(
        (call) => call.method == 'checkPermission'
            ? Future.value(false)
            : never.future,
      );
      expect(
        await service(
          resolver: resolving(['192.168.1.10']),
          interactiveTimeout: const Duration(milliseconds: 20),
        ).ensureForUrl('https://nas.casa', interactive: true),
        LocalNetworkPermissionResult.notNeeded,
      );
    });

    test('cache TTL solo esito non locale: dentro TTL niente DNS, '
        'scaduto ri-risolve e vede il locale', () async {
      mockPermission(check: false);
      var round = 0;
      var now = DateTime.utc(2027, 1, 2, 12);
      final svc = service(
        now: () => now,
        resolver: (host) async {
          resolvedHosts.add(host);
          round++;
          return [InternetAddress(round == 1 ? '8.8.8.8' : '192.168.1.10')];
        },
      );
      expect(
        await svc.ensureForUrl('https://nas.casa', interactive: false),
        LocalNetworkPermissionResult.notNeeded,
      );
      // Dentro il TTL breve l'esito non locale è riusato: il DNS
      // cambiato non si vede ancora, ma non si ri-risolve a ogni giro.
      expect(
        await svc.ensureForUrl('https://nas.casa', interactive: false),
        LocalNetworkPermissionResult.notNeeded,
      );
      expect(resolvedHosts, ['nas.casa']);
      now = now.add(const Duration(seconds: 31));
      expect(
        await svc.ensureForUrl('https://nas.casa', interactive: false),
        LocalNetworkPermissionResult.denied,
      );
      expect(resolvedHosts, ['nas.casa', 'nas.casa']);
    });

    test('coalescing in-flight: richieste concorrenti, una sola '
        'risoluzione; esito locale mai cacheato', () async {
      mockPermission(check: false);
      final gate = Completer<List<InternetAddress>>();
      var resolutions = 0;
      final svc = service(
        resolver: (host) {
          resolvedHosts.add(host);
          resolutions++;
          return gate.future;
        },
      );
      final pending = [
        for (var i = 0; i < 3; i++)
          svc.ensureForUrl('https://nas.casa', interactive: false),
      ];
      await Future<void>.delayed(Duration.zero);
      expect(resolutions, 1);
      gate.complete([InternetAddress('192.168.1.10')]);
      expect(
        await Future.wait(pending),
        everyElement(LocalNetworkPermissionResult.denied),
      );
      // Esito locale: nessuna cache, la chiamata dopo ri-risolve.
      expect(
        await svc.ensureForUrl('https://nas.casa', interactive: false),
        LocalNetworkPermissionResult.denied,
      );
      expect(resolutions, 2);
    });
  });
}
