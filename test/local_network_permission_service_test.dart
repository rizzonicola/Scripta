import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/services/local_network_permission_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('io.github.scripta/local_network');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <String>[];

  LocalNetworkPermissionService service({
    bool isAndroid = true,
    Duration interactiveTimeout = const Duration(seconds: 120),
  }) => LocalNetworkPermissionService(
    channel: channel,
    isAndroid: isAndroid,
    interactiveTimeout: interactiveTimeout,
  );

  void mockNative(Future<Object?> Function(MethodCall call) handler) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return handler(call);
    });
  }

  setUp(() => calls.clear());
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
  });

  test('VPN NetBird e pubblico: canale nativo mai toccato', () async {
    mockNative((_) async => false);
    for (final url in [
      'http://100.126.133.103:8888',
      'https://scripta-sr.poppi.cc',
    ]) {
      expect(
        await service().ensureForUrl(url, interactive: true),
        LocalNetworkPermissionResult.notNeeded,
        reason: url,
      );
    }
    expect(calls, isEmpty);
  });

  test('non Android: no-op anche in LAN', () async {
    mockNative((_) async => false);
    expect(
      await service(isAndroid: false)
          .ensureForUrl('http://192.168.1.128:8888', interactive: true),
      LocalNetworkPermissionResult.notNeeded,
    );
    expect(calls, isEmpty);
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
}
