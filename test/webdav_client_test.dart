import 'dart:async';
import 'dart:convert';
import 'dart:io' show HandshakeException;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:scripta/features/sync/webdav/webdav_client.dart';
import 'package:scripta/features/sync/webdav/webdav_connect.dart';
import 'package:scripta/features/sync/webdav/webdav_errors.dart';
import 'package:scripta/features/sync/webdav/webdav_manifest.dart';

import 'support/fake_webdav_server.dart';

const baseSegments = ['remote.php', 'dav', 'files', 'user', 'Scripta'];
const baseUrl = 'https://cloud.example.com/remote.php/dav/files/user/Scripta';

WebDavClient clientFor(
  FakeWebDavServer server, {
  String url = baseUrl,
  String username = 'user',
  String password = 'app-password',
}) => WebDavClient(
  baseUrl: url,
  username: username,
  password: password,
  httpClient: server.client,
);

FakeWebDavServer seeded({
  bool weakETags = false,
  bool honor = true,
  bool unquotedPropfindETags = false,
}) {
  final server = FakeWebDavServer(
    weakETags: weakETags,
    honorPreconditions: honor,
    unquotedPropfindETags: unquotedPropfindETags,
  );
  server.seedCollection(baseSegments);
  return server;
}

void main() {
  group('configurazione e sicurezza URL', () {
    test('HTTP pubblico rifiutato, HTTPS e HTTP LAN ammessi', () {
      final server = seeded();
      // Forma valida fuori allowlist a restrizione attiva: motivo
      // tipizzato dello switch in costruzione, non invalidConfig.
      expect(
        () => clientFor(server, url: 'http://cloud.example.com/dav'),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.httpBlockedBySetting,
          ),
        ),
      );
      expect(
        clientFor(
          server,
          url: 'http://192.168.1.10:8080/dav',
        ).isUnencryptedHttp,
        isTrue,
      );
      expect(clientFor(server).isHttps, isTrue);
      expect(
        () => clientFor(server, url: 'https://user:pass@cloud.example.com/'),
        throwsA(isA<WebDavException>()),
      );
    });

    test('segmenti traversal rifiutati prima della rete', () async {
      final server = seeded();
      final client = clientFor(server);
      for (final bad in [
        ['..', 'etc'],
        ['notes', '../manifest.json'],
        ['a/b'],
        [r'a\b'],
        [''],
        ['.'],
      ]) {
        await expectLater(
          client.getBytes(bad, maxBytes: 10),
          throwsA(isA<WebDavException>()),
        );
      }
      expect(server.requests, isEmpty);
    });

    test('Basic preemptive presente, mai in errori', () async {
      final server = seeded();
      server.intercept = (_) => http.Response('no', 401);
      final client = clientFor(server, password: 'segretissima');
      try {
        await client.options();
        fail('doveva lanciare');
      } on WebDavException catch (e) {
        expect(e.kind, WebDavErrorKind.authentication);
        expect(e.retryable, isFalse);
        expect(e.toString(), isNot(contains('segretissima')));
        expect(e.toString(), isNot(contains('cloud.example.com')));
      }
      expect(
        server.requests.single.headers['authorization'],
        startsWith('Basic '),
      );
    });

    test('redirect mai seguito: errore dedicato, una sola richiesta', () async {
      final server = seeded();
      server.intercept = (_) => http.Response(
        '',
        301,
        headers: {'location': 'https://evil.example.com/dav'},
      );
      final client = clientFor(server);
      await expectLater(
        client.propfind(const []),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.redirect,
          ),
        ),
      );
      expect(server.requests, hasLength(1));
    });
  });

  group('discovery e app password (funzioni pure)', () {
    test('Nextcloud da base, con sottopath, già DAV, cartella precisa', () {
      expect(
        discoverNextcloudWebDavUrl('https://cloud.example.com', 'user'),
        baseUrl,
      );
      expect(
        discoverNextcloudWebDavUrl('https://example.com/nextcloud/', 'user'),
        'https://example.com/nextcloud/remote.php/dav/files/user/Scripta',
      );
      expect(
        discoverNextcloudWebDavUrl(
          'https://cloud.example.com/remote.php/dav/files/user',
          'user',
        ),
        baseUrl,
      );
      expect(
        discoverNextcloudWebDavUrl(
          'https://cloud.example.com/remote.php/dav/files/user/Altra',
          'user',
        ),
        'https://cloud.example.com/remote.php/dav/files/user/Altra',
      );
      expect(
        discoverNextcloudWebDavUrl(
          'https://cloud.example.com',
          'mario@example.com',
          folder: 'Le mie note',
        ),
        'https://cloud.example.com/remote.php/dav/files/'
        'mario%40example.com/Le%20mie%20note',
      );
      // Forma valida fuori allowlist a restrizione attiva: motivo
      // tipizzato dello switch, non invalidConfig generico.
      expect(
        () => discoverNextcloudWebDavUrl('http://cloud.example.com', 'user'),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.httpBlockedBySetting,
          ),
        ),
      );
      expect(
        () => discoverNextcloudWebDavUrl(
          'https://cloud.example.com',
          'user',
          folder: '../evil',
        ),
        throwsA(isA<WebDavException>()),
      );
    });

    test('spazi di raggruppamento normalizzati, password vera intatta', () {
      expect(
        normalizeWebDavAppPassword('abcd efgh ijkl mnop'),
        'abcdefghijklmnop',
      );
      expect(normalizeWebDavAppPassword('  abcdefgh  '), 'abcdefgh');
      expect(
        normalizeWebDavAppPassword('correct horse battery!'),
        'correct horse battery!',
      );
    });
  });

  group('operazioni stateful', () {
    test('ensureCollection, put atomico, propfind, get, delete', () async {
      final server = seeded();
      final client = clientFor(server);
      await client.ensureCollection(const ['notes']);
      await client.ensureCollection(const ['notes']); // idempotente
      await client.putBytesAtomically(
        const ['notes', 'abc.md'],
        utf8.encode('# Ciao'),
        contentType: 'text/markdown; charset=utf-8',
      );
      // Nessun temp residuo, MOVE con Destination same-origin.
      expect(server.allPaths.where((p) => p.contains('scripta-tmp')), isEmpty);
      final move = server.requests.lastWhere((r) => r.method == 'MOVE');
      expect(move.headers['destination'], '$baseUrl/notes/abc.md');
      expect(move.headers['overwrite'], 'T');
      expect(
        server.fileBytes([...baseSegments, 'notes', 'abc.md']),
        utf8.encode('# Ciao'),
      );

      final entries = await client.propfind(const ['notes']);
      final note = entries.firstWhere((e) => e.name == 'abc.md');
      expect(note.segments, ['notes', 'abc.md']);
      expect(note.size, 6);
      expect(note.hasStrongETag, isTrue);
      expect(note.lastModified, isNotNull);

      final download = await client.getBytes(
        const ['notes', 'abc.md'],
        maxBytes: 1024,
        ifNoneMatch: note.etag,
      );
      expect(download.notModified, isTrue);
      expect(download.bytes, isEmpty);

      expect(await client.deleteIfExists(const ['notes', 'abc.md']), isTrue);
      expect(await client.deleteIfExists(const ['notes', 'abc.md']), isFalse);
      expect(await client.stat(const ['notes', 'abc.md']), isNull);
    });

    test(
      'putStream con Content-Length, download streaming con tetto',
      () async {
        final server = seeded();
        final client = clientFor(server);
        await client.ensureCollection(const ['attachments']);
        final data = List.generate(10000, (i) => i % 251);
        await client.putStreamAtomically(
          const ['attachments', 'a.jpg'],
          Stream.fromIterable([data.sublist(0, 4000), data.sublist(4000)]),
          contentLength: data.length,
          contentType: 'image/jpeg',
        );
        final put = server.requests.firstWhere((r) => r.method == 'PUT');
        expect(put.contentLength, data.length);
        expect(put.headers.containsKey('transfer-encoding'), isFalse);

        final download = await client.download(const [
          'attachments',
          'a.jpg',
        ], maxBytes: data.length);
        final received = await download.stream.fold<List<int>>(
          [],
          (acc, chunk) => acc..addAll(chunk),
        );
        expect(received, data);

        // Content-Length dichiarato oltre tetto: rifiuto sugli header.
        await expectLater(
          client.download(const ['attachments', 'a.jpg'], maxBytes: 10),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.kind,
              'kind',
              WebDavErrorKind.invalidResponse,
            ),
          ),
        );
      },
    );

    test('getBytes oltre tetto = invalidResponse', () async {
      final server = seeded();
      server.seedFile([...baseSegments, 'big.md'], List.filled(100, 65));
      final client = clientFor(server);
      await expectLater(
        client.getBytes(const ['big.md'], maxBytes: 10),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.invalidResponse,
          ),
        ),
      );
    });

    test('manifest roundtrip via client', () async {
      final server = seeded();
      final client = clientFor(server);
      const manifest = WebDavManifest(
        vaultId: '11111111-1111-4111-8111-111111111111',
        generation: 1,
        prevManifestSha256: null,
        generatedAt: 1000,
      );
      await client.putBytesAtomically(
        WebDavClient.manifestSegments,
        manifest.encode(),
        contentType: 'application/json',
      );
      final result = await client.getManifest();
      expect(result.manifest!.generation, 1);
      expect(result.etag, isNotNull);
      final cached = await client.getManifest(ifNoneMatch: result.etag);
      expect(cached.notModified, isTrue);
    });

    test('getManifest assente = null, non errore; stat su file', () async {
      final server = seeded();
      final client = clientFor(server);
      final result = await client.getManifest();
      expect(result.manifest, isNull);
      expect(result.notModified, isFalse);
      await client.putBytes(const ['a.md'], utf8.encode('x'));
      final entry = await client.stat(const ['a.md']);
      expect(entry!.isCollection, isFalse);
      expect(entry.size, 1);
    });

    test('atomico con If-Match destinazione: match ok, mismatch 412', () async {
      final server = seeded();
      final client = clientFor(server);
      await client.putBytesAtomically(
        const ['manifest.json'],
        utf8.encode('v1'),
        ifNoneMatchStar: true,
      );
      final entry = await client.stat(const ['manifest.json']);
      await client.putBytesAtomically(
        const ['manifest.json'],
        utf8.encode('v2'),
        ifMatch: entry!.etag,
      );
      expect(
        server.fileBytes([...baseSegments, 'manifest.json']),
        utf8.encode('v2'),
      );
      await expectLater(
        client.putBytesAtomically(
          const ['manifest.json'],
          utf8.encode('v3'),
          ifMatch: entry.etag, // ETag vecchio
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.preconditionFailed,
          ),
        ),
      );
      await expectLater(
        client.putBytesAtomically(
          const ['manifest.json'],
          utf8.encode('v3'),
          ifNoneMatchStar: true,
        ),
        throwsA(isA<WebDavException>()),
      );
      // Contenuto intatto e nessun temp residuo dopo i fallimenti.
      expect(
        server.fileBytes([...baseSegments, 'manifest.json']),
        utf8.encode('v2'),
      );
      expect(server.allPaths.where((p) => p.contains('scripta-tmp')), isEmpty);
    });
  });

  group('precondizioni ed ETag deboli', () {
    test('getetag PROPFIND senza virgolette (WsgiDAV): secondo giro atomico '
        'con precondizione riesce', () async {
      // Regressione reale: header ETag virgolettato, getetag nudo.
      // Prima del fix _checkDestination confrontava le forme grezze
      // e ogni scrittura dal secondo sync falliva 412 per sempre.
      final server = seeded(unquotedPropfindETags: true);
      final client = clientFor(server);
      final firstEtag = await client.putBytesAtomically(
        const ['manifest.json'],
        utf8.encode('v1'),
        ifNoneMatchStar: true,
      );
      expect(firstEtag, startsWith('"'));

      // PROPFIND emette getetag nudo: il client lo canonicalizza.
      final entry = await client.stat(const ['manifest.json']);
      expect(entry!.etag, firstEtag);
      expect(entry.hasStrongETag, isTrue);

      // If-None-Match con ETag da PROPFIND: 304, non riscarica.
      final cached = await client.getBytes(
        const ['manifest.json'],
        maxBytes: 1024,
        ifNoneMatch: entry.etag,
      );
      expect(cached.notModified, isTrue);

      // Secondo giro: scrittura atomica con precondizione su
      // destinazione riletta via PROPFIND (forma nuda sul filo).
      final secondEtag = await client.putBytesAtomically(
        const ['manifest.json'],
        utf8.encode('v2'),
        ifMatch: entry.etag,
      );
      expect(
        server.fileBytes([...baseSegments, 'manifest.json']),
        utf8.encode('v2'),
      );

      // Anche un If-Match passato in forma nuda (stato salvato da
      // una versione precedente) viene inviato virgolettato.
      final bare = secondEtag!.substring(1, secondEtag.length - 1);
      await client.putBytes(
        const ['manifest.json'],
        utf8.encode('v3'),
        ifMatch: bare,
      );
      final put = server.requests.lastWhere((r) => r.method == 'PUT');
      expect(put.headers['if-match'], secondEtag);

      // La precondizione resta vera: ETag vecchio = 412.
      await expectLater(
        client.putBytesAtomically(
          const ['manifest.json'],
          utf8.encode('v4'),
          ifMatch: entry.etag,
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.preconditionFailed,
          ),
        ),
      );
      expect(
        server.fileBytes([...baseSegments, 'manifest.json']),
        utf8.encode('v3'),
      );
    });

    test(
      'getetag debole senza virgolette: resta debole, If-Match mai inviato',
      () async {
        final server = seeded(weakETags: true, unquotedPropfindETags: true);
        final client = clientFor(server);
        await client.putBytes(const ['a.md'], utf8.encode('x'));
        final entry = await client.stat(const ['a.md']);
        expect(entry!.etag, startsWith('W/"'));
        expect(entry.hasStrongETag, isFalse);
        expect(strongETagOrNull(entry.etag), isNull);
        await client.putBytes(
          const ['a.md'],
          utf8.encode('y'),
          ifMatch: entry.etag,
        );
        final puts = server.requests.where((r) => r.method == 'PUT').toList();
        expect(puts.last.headers.containsKey('if-match'), isFalse);
      },
    );

    test(
      'If-Match sbagliato = 412 retryable; If-None-Match * su esistente',
      () async {
        final server = seeded();
        final client = clientFor(server);
        await client.putBytes(const ['manifest.json'], utf8.encode('{}'));
        await expectLater(
          client.putBytes(
            const ['manifest.json'],
            utf8.encode('{}'),
            ifMatch: '"sbagliato"',
          ),
          throwsA(
            isA<WebDavException>()
                .having(
                  (e) => e.kind,
                  'kind',
                  WebDavErrorKind.preconditionFailed,
                )
                .having((e) => e.retryable, 'retryable', isTrue),
          ),
        );
        await expectLater(
          client.putBytes(
            const ['manifest.json'],
            utf8.encode('{}'),
            ifNoneMatchStar: true,
          ),
          throwsA(isA<WebDavException>()),
        );
      },
    );

    test('ETag debole: If-Match mai inviato', () async {
      final server = seeded(weakETags: true);
      final client = clientFor(server);
      final etag = await client.putBytes(const ['a.md'], utf8.encode('x'));
      expect(etag, startsWith('W/'));
      expect(strongETagOrNull(etag), isNull);
      await client.putBytes(const ['a.md'], utf8.encode('y'), ifMatch: etag);
      final puts = server.requests.where((r) => r.method == 'PUT').toList();
      expect(puts.last.headers.containsKey('if-match'), isFalse);
    });

    test('verifyPreconditions: supportate e ignorate', () async {
      final honoring = seeded();
      expect(await clientFor(honoring).verifyPreconditions(), isTrue);
      expect(
        honoring.allPaths.where((p) => p.contains('scripta-tmp')),
        isEmpty,
      );
      final ignoring = seeded(honor: false);
      expect(await clientFor(ignoring).verifyPreconditions(), isFalse);
      expect(
        ignoring.allPaths.where((p) => p.contains('scripta-tmp')),
        isEmpty,
      );
    });
  });

  group('capacità, quota, errori', () {
    test('OPTIONS + quota RFC4331', () async {
      final server = FakeWebDavServer(
        quotaUsedBytes: 1234,
        quotaAvailableBytes: 9999,
      );
      server.seedCollection(baseSegments);
      final client = clientFor(server);
      final caps = await client.options();
      expect(caps.supportsPropfind, isTrue);
      expect(caps.supportsMove, isTrue);
      final quota = await client.quota();
      expect(quota.usedBytes, 1234);
      expect(quota.availableBytes, 9999);
    });

    test('quota oltre cap ingestione: sconosciuta, mai overflow', () async {
      final server = FakeWebDavServer(
        quotaUsedBytes: 9223372036854775807,
        quotaAvailableBytes: 9223372036854775807,
      );
      server.seedCollection(baseSegments);
      final quota = await clientFor(server).quota();
      expect(quota.usedBytes, isNull);
      expect(quota.availableBytes, isNull);
    });

    test('mappa errori: 403/404/409/413/423/429/503/507', () async {
      final cases = <int, (WebDavErrorKind, bool)>{
        403: (WebDavErrorKind.forbidden, false),
        404: (WebDavErrorKind.notFound, false),
        409: (WebDavErrorKind.parentMissing, false),
        413: (WebDavErrorKind.tooLarge, false),
        423: (WebDavErrorKind.locked, true),
        429: (WebDavErrorKind.rateLimited, true),
        503: (WebDavErrorKind.serverError, true),
        507: (WebDavErrorKind.quotaExceeded, false),
      };
      for (final entry in cases.entries) {
        final server = seeded();
        server.intercept = (_) =>
            http.Response('', entry.key, headers: {'retry-after': '120'});
        final client = clientFor(server);
        try {
          await client.options();
          fail('HTTP ${entry.key} doveva lanciare');
        } on WebDavException catch (e) {
          expect(e.kind, entry.value.$1, reason: 'HTTP ${entry.key}');
          expect(e.retryable, entry.value.$2, reason: 'HTTP ${entry.key}');
          expect(e.statusCode, entry.key);
          if (entry.value.$2) {
            expect(e.retryAfter, const Duration(seconds: 120));
          }
        }
      }
    });

    test('Retry-After data HTTP e tetto 1h', () {
      expect(parseRetryAfter('999999'), const Duration(hours: 1));
      expect(parseRetryAfter('-5'), isNull);
      expect(parseRetryAfter('garbage'), isNull);
      final now = DateTime.utc(2027, 1, 1);
      expect(
        parseRetryAfter('Fri, 01 Jan 2027 00:02:00 GMT', now: now),
        const Duration(minutes: 2),
      );
    });

    test('PROPFIND 200 HTML = notWebDav', () async {
      final server = seeded();
      server.intercept = (_) => http.Response('<html>ciao</html>', 200);
      await expectLater(
        clientFor(server).propfind(const []),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.notWebDav,
          ),
        ),
      );
    });
  });

  group('parsing 207 ostile', () {
    Future<List<WebDavEntry>> propfindWithBody(String body) {
      final server = seeded();
      server.intercept = (request) => request.method == 'PROPFIND'
          ? http.Response(
              body,
              207,
              headers: {'content-type': 'application/xml'},
            )
          : null;
      return clientFor(server).propfind(const ['notes']);
    }

    String multistatus(String responses) =>
        '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">'
        '$responses</d:multistatus>';

    String response(String href) =>
        '<d:response><d:href>$href</d:href><d:propstat><d:prop>'
        '<d:resourcetype/><d:getetag>"e1"</d:getetag>'
        '<d:getcontentlength>3</d:getcontentlength>'
        '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
        '</d:response>';

    test('href fuori base/origine/traversal scartati, validi tenuti', () async {
      final entries = await propfindWithBody(
        multistatus(
          response('/remote.php/dav/files/user/Scripta/notes/ok.md') +
              response('/remote.php/dav/files/user/Altro/evil.md') +
              response(
                'https://evil.example.com/remote.php/dav/files/user/Scripta/x.md',
              ) +
              response('/remote.php/dav/files/user/Scripta/%2e%2e/evil.md') +
              response('/remote.php/dav/files/user/Scripta/notes/a%2Fb.md') +
              response(
                '//evil.example.com/remote.php/dav/files/user/Scripta/x.md',
              ),
        ),
      );
      expect(entries.map((e) => e.segments), [
        ['notes', 'ok.md'],
      ]);
    });

    test('percent-decode una volta sola', () async {
      final entries = await propfindWithBody(
        multistatus(
          response('/remote.php/dav/files/user/Scripta/notes/a%2520b.md'),
        ),
      );
      expect(entries.single.segments, ['notes', 'a%20b.md']);
    });

    test('XXE/DOCTYPE rifiutati, XML rotto rifiutato', () async {
      for (final body in [
        '<?xml version="1.0"?><!DOCTYPE d [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>'
            '${multistatus(response('/x'))}',
        '<d:multistatus><d:response>',
        '<html></html>',
      ]) {
        await expectLater(
          propfindWithBody(body),
          throwsA(isA<WebDavException>()),
        );
      }
    });

    test('namespace diversi (sabre/apache style) parsati per local name', () async {
      final entries = await propfindWithBody(
        '<?xml version="1.0"?>'
        '<multistatus xmlns="DAV:"><response>'
        '<href>/remote.php/dav/files/user/Scripta/notes/</href>'
        '<propstat><prop><resourcetype><collection/></resourcetype></prop>'
        '<status>HTTP/1.1 200 OK</status></propstat></response></multistatus>',
      );
      expect(entries.single.isCollection, isTrue);
      expect(entries.single.segments, ['notes']);
    });

    test(
      'pre-scan sopra 512KiB: tetti elementi/profondità/attributi/testo',
      () async {
        // Padding innocuo oltre soglia: il costrutto ostile sta prima,
        // così l'abort è quello del tetto mirato, non del padding.
        final pad = '<pad/>' * 100000;
        String big(String hostile) => multistatus('$hostile$pad');
        final deep = '${'<x>' * 65}${'</x>' * 65}';
        final manyAttrs =
            '<x ${List.generate(65, (i) => 'a$i="v"').join(' ')}/>';
        final attrsTotal = List.generate(
          1600,
          (_) => '<x ${List.generate(64, (i) => 'a$i="v"').join(' ')}/>',
        ).join();
        for (final body in [
          big(deep),
          big(manyAttrs),
          attrsTotal.length > 512 * 1024
              ? multistatus(attrsTotal)
              : big(attrsTotal),
          big('<x>${'t' * (64 * 1024 + 1)}</x>'),
          big('<x><![CDATA[${'t' * (64 * 1024 + 1)}]]></x>'),
          big('<!--${'t' * (64 * 1024 + 1)}-->'),
          big('<?pi ${'t' * (64 * 1024 + 1)}?>'),
          multistatus('<x/>' * 700001),
        ]) {
          expect(body.length, greaterThan(512 * 1024));
          await expectLater(
            propfindWithBody(body),
            throwsA(
              isA<WebDavException>().having(
                (e) => e.kind,
                'kind',
                WebDavErrorKind.invalidResponse,
              ),
            ),
          );
        }
      },
    );

    test(
      'pre-scan sopra 512KiB: CDATA/testo piccoli contano nel budget nodi',
      () async {
        // Amplificazione DOM senza elementi: prima i CDATA/testo
        // controllavano solo la lunghezza singola, quindi 700k+ nodi
        // minuscoli passavano tutti i tetti e gonfiavano il DOM.
        for (final body in [
          multistatus('<![CDATA[x]]>' * 700001),
          // Il CDATA spezza anche i nodi testo: 400k coppie
          // testo+CDATA vuoto = 800k nodi da pochi MB.
          multistatus('x<![CDATA[]]>' * 400000),
        ]) {
          expect(body.length, greaterThan(512 * 1024));
          await expectLater(
            propfindWithBody(body),
            throwsA(
              isA<WebDavException>().having(
                (e) => e.kind,
                'kind',
                WebDavErrorKind.invalidResponse,
              ),
            ),
          );
        }
        // Caso legittimo sopra soglia: pochi CDATA/testo passano e
        // la risposta valida si parsa come sempre.
        final pad = '<pad/>' * 100000;
        final body = multistatus(
          '${response('/remote.php/dav/files/user/Scripta/notes/ok.md')}'
          '<x>testo<![CDATA[ok]]></x>$pad',
        );
        expect(body.length, greaterThan(512 * 1024));
        final entries = await propfindWithBody(body);
        expect(entries.single.segments, ['notes', 'ok.md']);
      },
    );

    test(
      'pre-scan sopra 512KiB: nomi/valori attributo enormi rifiutati',
      () async {
        final pad = '<pad/>' * 100000;
        String big(String hostile) => multistatus('$hostile$pad');
        final huge = 'v' * (64 * 1024 + 1);
        for (final body in [
          big('<x a="$huge"/>'),
          big('<x ${'a' * (64 * 1024 + 1)}="v"/>'),
          big('<${'x' * (64 * 1024 + 1)}/>'),
        ]) {
          expect(body.length, greaterThan(512 * 1024));
          await expectLater(
            propfindWithBody(body),
            throwsA(
              isA<WebDavException>().having(
                (e) => e.kind,
                'kind',
                WebDavErrorKind.invalidResponse,
              ),
            ),
          );
        }
      },
    );

    test('pre-scan sopra 512KiB: fixture grandi Nextcloud/WsgiDAV invariate', () async {
      String entries({
        required bool quotedETag,
        required String extraProp,
      }) => List.generate(3000, (i) {
        final etag = quotedETag ? '"etag-$i"' : 'etag-$i';
        return '<d:response>'
            '<d:href>/remote.php/dav/files/user/Scripta/notes/n$i.md</d:href>'
            '<d:propstat><d:prop><d:resourcetype/>'
            '<d:getetag>$etag</d:getetag>'
            '<d:getcontentlength>$i</d:getcontentlength>'
            '<d:getcontenttype>text/markdown</d:getcontenttype>'
            '$extraProp'
            '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
            '</d:response>';
      }).join();
      // Stile Nextcloud/sabre: namespace extra sulla radice, ETag
      // virgolettati, proprietà oc: sconosciute ignorate.
      final nextcloud =
          '<?xml version="1.0" encoding="utf-8"?>'
          '<d:multistatus xmlns:d="DAV:" '
          'xmlns:oc="http://owncloud.org/ns" '
          'xmlns:nc="http://nextcloud.org/ns">'
          '${entries(quotedETag: true, extraProp: '<oc:fileid>123</oc:fileid>')}'
          '</d:multistatus>';
      // Stile WsgiDAV: getetag senza virgolette.
      final wsgidav = multistatus(entries(quotedETag: false, extraProp: ''));
      for (final body in [nextcloud, wsgidav]) {
        expect(body.length, greaterThan(512 * 1024));
        final parsed = await propfindWithBody(body);
        expect(parsed, hasLength(3000));
        expect(parsed.first.etag, '"etag-0"');
        expect(parsed.first.contentType, 'text/markdown');
        expect(parsed.last.segments, ['notes', 'n2999.md']);
        expect(parsed.last.size, 2999);
      }
    });

    test(
      'ETag/contentType enormi o con controlli: null, mai troncati',
      () async {
        String resp(String etag, String contentType) =>
            '<d:response>'
            '<d:href>/remote.php/dav/files/user/Scripta/notes/ok.md</d:href>'
            '<d:propstat><d:prop><d:resourcetype/>'
            '<d:getetag>$etag</d:getetag>'
            '<d:getcontenttype>$contentType</d:getcontenttype>'
            '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
            '</d:response>';
        final huge = await propfindWithBody(
          multistatus(resp('"${'e' * 600}"', 'text/${'x' * 300}')),
        );
        expect(huge.single.etag, isNull);
        expect(huge.single.hasStrongETag, isFalse);
        expect(huge.single.contentType, isNull);
        final controls = await propfindWithBody(
          multistatus(resp('"e&#1;x"', 'text/plain&#1;x')),
        );
        expect(controls.single.etag, isNull);
        expect(controls.single.contentType, isNull);
        final ok = await propfindWithBody(
          multistatus(resp('"e1"', 'text/markdown; charset=utf-8')),
        );
        expect(ok.single.etag, '"e1"');
        expect(ok.single.contentType, 'text/markdown; charset=utf-8');
      },
    );

    test('header ETag enorme: null in download', () async {
      final server = seeded();
      server.intercept = (request) => request.method == 'GET'
          ? http.Response('ciao', 200, headers: {'etag': '"${'e' * 600}"'})
          : null;
      final download = await clientFor(server)
          .getBytes(const ['notes', 'ok.md'], maxBytes: 1024);
      expect(download.etag, isNull);
    });

    test('cartella tetto 255 byte UTF-8, username colon/bidi rifiutati', () {
      expect(isValidWebDavFolderName('€' * 85), isTrue); // 255 byte
      expect(isValidWebDavFolderName('€' * 86), isFalse); // 258 byte
      expect(isValidWebDavFolderName('x' * 100), isTrue);
      for (final user in [
        'user:name',
        'us\u202eer',
        'us\u2066er',
        'us\u200ber',
        'us\u200fer',
        'us\ufeffer',
      ]) {
        expect(
          () => discoverNextcloudWebDavUrl('https://cloud.example.com', user),
          throwsA(isA<WebDavException>()),
          reason: user,
        );
        expect(
          () => clientFor(seeded(), username: user),
          throwsA(isA<WebDavException>()),
          reason: user,
        );
      }
      expect(
        discoverNextcloudWebDavUrl(
          'https://cloud.example.com',
          'mario@example.com',
        ),
        contains('mario%40example.com'),
      );
    });
  });

  group('review P1/P2', () {
    test(
      'propfind lega href a richiesta: depth0 e figli diretti depth1',
      () async {
        String resp(String href) =>
            '<d:response><d:href>$href</d:href><d:propstat><d:prop>'
            '<d:resourcetype/><d:getetag>"e"</d:getetag>'
            '<d:getcontentlength>1</d:getcontentlength></d:prop>'
            '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>';
        final body =
            '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">'
            '${resp('/remote.php/dav/files/user/Scripta/notes/')}'
            '${resp('/remote.php/dav/files/user/Scripta/notes/ok.md')}'
            '${resp('/remote.php/dav/files/user/Scripta/notes/sub/deep.md')}'
            '${resp('/remote.php/dav/files/user/Scripta/manifest.json')}'
            '${resp('/remote.php/dav/files/user/Scripta/attachments/evil.jpg')}'
            '</d:multistatus>';
        final server = seeded();
        server.intercept = (r) =>
            r.method == 'PROPFIND' ? http.Response(body, 207) : null;
        final client = clientFor(server);
        final depth1 = await client.propfind(const ['notes'], depth: 1);
        expect(depth1.map((e) => e.segments.join('/')), [
          'notes',
          'notes/ok.md',
        ]);
        final depth0 = await client.propfind(const ['notes'], depth: 0);
        expect(depth0.map((e) => e.segments.join('/')), ['notes']);
        final stat = await client.stat(const ['notes']);
        expect(stat!.segments, ['notes']);
      },
    );

    test('guardie segmenti vuoti e move self/discendente', () async {
      final server = seeded();
      final client = clientFor(server);
      await expectLater(
        client.delete(const []),
        throwsA(isA<WebDavException>()),
      );
      await expectLater(
        client.putBytes(const [], [1]),
        throwsA(isA<WebDavException>()),
      );
      await expectLater(
        client.move(const ['a'], const ['a']),
        throwsA(isA<WebDavException>()),
      );
      await expectLater(
        client.move(const ['a'], const ['a', 'b']),
        throwsA(isA<WebDavException>()),
      );
      await expectLater(
        client.move(const [], const ['b']),
        throwsA(isA<WebDavException>()),
      );
      expect(server.requests, isEmpty);
    });

    test('TLS/handshake mappato kind tls non retryable, senza URL', () async {
      final server = seeded();
      server.intercept = (_) =>
          throw const HandshakeException('cert for cloud.example.com');
      try {
        await clientFor(server).options();
        fail('doveva lanciare');
      } on WebDavException catch (e) {
        expect(e.kind, WebDavErrorKind.tls);
        expect(e.retryable, isFalse);
        expect(e.toString(), isNot(contains('cloud.example.com')));
      }
    });

    test('errori stream download mappati WebDavException', () async {
      final streaming = MockClient.streaming((request, body) async {
        return http.StreamedResponse(
          Stream<List<int>>.error(
            http.ClientException('socket reset https://cloud.example.com/x'),
          ),
          200,
          headers: {'etag': '"e1"'},
        );
      });
      final client = WebDavClient(
        baseUrl: baseUrl,
        username: 'user',
        password: 'app-password',
        httpClient: streaming,
      );
      final download = await client.download(const ['a.md'], maxBytes: 100);
      await expectLater(
        download.stream.toList(),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.network,
          ),
        ),
      );
    });

    test('upload: stream rotto e conteggio errato = localError', () async {
      final server = seeded();
      final client = clientFor(server);
      await expectLater(
        client.putStream(
          const ['a.bin'],
          Stream<List<int>>.error(StateError('disco rotto')),
          contentLength: 10,
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.localError,
          ),
        ),
      );
      await expectLater(
        client.putStream(
          const ['a.bin'],
          Stream.fromIterable([
            [1, 2, 3],
          ]),
          contentLength: 10,
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.localError,
          ),
        ),
      );
      await expectLater(
        client.putStream(
          const ['a.bin'],
          Stream.fromIterable([List.filled(20, 1)]),
          contentLength: 10,
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.localError,
          ),
        ),
      );
    });

    test('discovery: mismatch utente, legacy ownCloud, username dot', () {
      expect(
        () => discoverNextcloudWebDavUrl(
          'https://cloud.example.com/remote.php/dav/files/altro/Scripta',
          'user',
        ),
        throwsA(isA<WebDavException>()),
      );
      expect(
        discoverNextcloudWebDavUrl(
          'https://cloud.example.com/remote.php/webdav',
          'user',
        ),
        'https://cloud.example.com/remote.php/webdav/Scripta',
      );
      expect(
        () => discoverNextcloudWebDavUrl('https://cloud.example.com', '..'),
        throwsA(isA<WebDavException>()),
      );
      expect(isValidWebDavFolderName(' Scripta'), isFalse);
      expect(isValidWebDavFolderName('Scripta '), isFalse);
      expect(isValidWebDavFolderName('Scr\u202eipta'), isFalse);
      expect(isValidWebDavFolderName('Le mie note'), isTrue);
    });

    test('password normalization solo esplicita', () async {
      final grouped = FakeWebDavServer(password: 'abcd efgh ijkl mnop');
      grouped.seedCollection(baseSegments);
      final plain = WebDavClient(
        baseUrl: baseUrl,
        username: 'user',
        password: 'abcd efgh ijkl mnop',
        httpClient: grouped.client,
      );
      await plain.options(); // intatta: auth ok

      final nextcloud = FakeWebDavServer(password: 'abcdefghijklmnop');
      nextcloud.seedCollection(baseSegments);
      final normalized = WebDavClient(
        baseUrl: baseUrl,
        username: 'user',
        password: 'abcd efgh ijkl mnop',
        httpClient: nextcloud.client,
        normalizeAppPassword: true,
      );
      await normalized.options();
    });

    test('OPTIONS senza DAV/Allow, Digest-only, mkcol 405 su file', () async {
      final noHeaders = seeded();
      noHeaders.intercept = (_) => http.Response('', 200);
      await expectLater(
        clientFor(noHeaders).options(),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.notWebDav,
          ),
        ),
      );

      final digest = seeded();
      digest.intercept = (_) => http.Response(
        '',
        401,
        headers: {'www-authenticate': 'Digest realm="dav", nonce="x"'},
      );
      await expectLater(
        clientFor(digest).options(),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.digestOnly,
          ),
        ),
      );

      final server = seeded();
      server.seedFile([...baseSegments, 'notes'], [1]);
      await expectLater(
        clientFor(server).mkcol(const ['notes']),
        throwsA(isA<WebDavException>()),
      );
    });

    test(
      '408/425 retryable, Retry-After overflow, delete 202, 304 spurio',
      () async {
        for (final status in [408, 425]) {
          final server = seeded();
          server.intercept = (_) => http.Response('', status);
          try {
            await clientFor(server).options();
            fail('doveva lanciare');
          } on WebDavException catch (e) {
            expect(e.retryable, isTrue, reason: 'HTTP $status');
          }
        }
        expect(
          parseRetryAfter('99999999999999999999'),
          const Duration(hours: 1),
        );

        final accepted = seeded();
        accepted.intercept = (_) => http.Response('', 202);
        await expectLater(
          clientFor(accepted).delete(const ['a.md']),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.retryable,
              'retryable',
              isTrue,
            ),
          ),
        );

        final spurious = seeded();
        spurious.intercept = (_) => http.Response('', 304);
        await expectLater(
          clientFor(spurious).getBytes(const ['a.md'], maxBytes: 10),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.kind,
              'kind',
              WebDavErrorKind.invalidResponse,
            ),
          ),
        );
      },
    );

    test('atomico ritorna ETag MOVE; grammatica ETag', () async {
      final server = seeded();
      final client = clientFor(server);
      final etag = await client.putBytesAtomically(const [
        'a.md',
      ], utf8.encode('x'));
      expect(etag, isNotNull);
      expect(strongETagOrNull(etag), etag);
      expect(strongETagOrNull('"con spazio"'), isNull);
      expect(strongETagOrNull('"a"b"'), isNull);
      expect(strongETagOrNull('"${'x' * 300}"'), isNull);
      expect(strongETagOrNull('W/"abc"'), isNull);
      expect(strongETagOrNull('"abc-123_~"'), '"abc-123_~"');
    });
  });

  group('review della review', () {
    WebDavClient streamingClient(
      Future<http.StreamedResponse> Function(
        http.BaseRequest request,
        Stream<List<int>> body,
      )
      handler,
    ) => WebDavClient(
      baseUrl: baseUrl,
      username: 'user',
      password: 'app-password',
      httpClient: MockClient.streaming(handler),
    );

    test('putStream: 401 precoce con sorgente lenta/infinita, subscription '
        'cancellata e status non mascherato da localError', () async {
      var cancelled = false;
      Timer? timer;
      late StreamController<List<int>> controller;
      controller = StreamController<List<int>>(
        onListen: () {
          controller.add([1, 2, 3]);
          timer = Timer.periodic(
            const Duration(milliseconds: 10),
            (_) => controller.add([1]),
          );
        },
        onCancel: () {
          cancelled = true;
          timer?.cancel();
        },
      );
      final client = streamingClient(
        (request, body) async => http.StreamedResponse(
          const Stream.empty(),
          401,
          headers: {'www-authenticate': 'Basic realm="dav"'},
        ),
      );
      await expectLater(
        client.putStream(
          const ['a.bin'],
          controller.stream,
          contentLength: 1000000,
        ),
        throwsA(
          isA<WebDavException>()
              .having((e) => e.kind, 'kind', WebDavErrorKind.authentication)
              .having((e) => e.statusCode, 'statusCode', 401),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(cancelled, isTrue);
    });

    test(
      'putStream: over-length su sorgente infinita si ferma e cancella',
      () async {
        var cancelled = false;
        Timer? timer;
        late StreamController<List<int>> controller;
        controller = StreamController<List<int>>(
          onListen: () {
            controller.add(List.filled(20, 1)); // oltre i 10 dichiarati
            timer = Timer.periodic(
              const Duration(milliseconds: 10),
              (_) => controller.add([1]),
            );
          },
          onCancel: () {
            cancelled = true;
            timer?.cancel();
          },
        );
        final client = streamingClient((request, body) async {
          await body.drain<void>();
          return http.StreamedResponse(const Stream.empty(), 201);
        });
        await expectLater(
          client.putStream(
            const ['a.bin'],
            controller.stream,
            contentLength: 10,
          ),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.kind,
              'kind',
              WebDavErrorKind.localError,
            ),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(cancelled, isTrue);
      },
    );

    test('putStream: status server vince su over-length locale', () async {
      final client = streamingClient(
        (request, body) async =>
            http.StreamedResponse(const Stream.empty(), 507),
      );
      await expectLater(
        client.putStream(
          const ['a.bin'],
          Stream.fromIterable([List.filled(20, 1)]),
          contentLength: 10,
        ),
        throwsA(
          isA<WebDavException>()
              .having((e) => e.kind, 'kind', WebDavErrorKind.quotaExceeded)
              .having((e) => e.statusCode, 'statusCode', 507),
        ),
      );
    });

    test('move su antenato rifiutato prima della rete', () async {
      final server = seeded();
      final client = clientFor(server);
      await expectLater(
        client.move(const ['a', 'b'], const ['a']),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.invalidConfig,
          ),
        ),
      );
      await expectLater(
        client.move(const ['a', 'b', 'c'], const ['a', 'b']),
        throwsA(isA<WebDavException>()),
      );
      expect(server.requests, isEmpty);
      // Prefisso di stringa ma non di segmento: non è un antenato,
      // la richiesta parte (404: sorgente assente).
      await expectLater(
        client.move(const ['ab'], const ['a']),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.notFound,
          ),
        ),
      );
    });

    test('href duplicati: identici dedup, ambigui rifiutati', () async {
      String resp(
        String href, {
        String etag = '"e1"',
        int size = 3,
        bool collection = false,
      }) =>
          '<d:response><d:href>$href</d:href><d:propstat><d:prop>'
          '<d:resourcetype>${collection ? '<d:collection/>' : ''}'
          '</d:resourcetype><d:getetag>$etag</d:getetag>'
          '<d:getcontentlength>$size</d:getcontentlength></d:prop>'
          '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>';
      const href = '/remote.php/dav/files/user/Scripta/notes/ok.md';
      Future<List<WebDavEntry>> propfind(String responses) {
        final server = seeded();
        server.intercept = (r) => r.method == 'PROPFIND'
            ? http.Response(
                '<?xml version="1.0"?>'
                '<d:multistatus xmlns:d="DAV:">$responses</d:multistatus>',
                207,
              )
            : null;
        return clientFor(server).propfind(const ['notes']);
      }

      final identical = await propfind(resp(href) + resp(href));
      expect(identical, hasLength(1));
      // Stesso href, ETag/size diversi: ambiguo.
      await expectLater(
        propfind(resp(href) + resp(href, etag: '"e2"', size: 9)),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.invalidResponse,
          ),
        ),
      );
      // Stesso href, file contro collection: ambiguo.
      await expectLater(
        propfind(resp(href) + resp(href, collection: true)),
        throwsA(isA<WebDavException>()),
      );
    });

    test('TLS: host/path con tls/ssl non sono errori TLS', () async {
      for (final error in [
        http.ClientException(
          'Connection reset https://tls.example.com/ssl/dav',
        ),
        http.ClientException(
          'Failed host lookup',
          Uri.parse('https://certificate.example.com/dav'),
        ),
        http.ClientException("Failed host lookup: 'ssl.example.com'"),
      ]) {
        final server = seeded();
        server.intercept = (_) => throw error;
        try {
          await clientFor(server).options();
          fail('doveva lanciare');
        } on WebDavException catch (e) {
          expect(e.kind, WebDavErrorKind.network, reason: '$error');
          expect(e.retryable, isTrue, reason: '$error');
        }
      }
      // Messaggio TLS vero, senza tipo dedicato: resta tls.
      final server = seeded();
      server.intercept = (_) =>
          throw http.ClientException('TLS handshake failed');
      await expectLater(
        clientFor(server).options(),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.tls,
          ),
        ),
      );
    });
  });

  group('scrittura atomica', () {
    test('beforeMove che lancia: niente MOVE, temp rimosso', () async {
      final server = seeded();
      server.seedFile([
        ...baseSegments,
        'manifest.json',
      ], utf8.encode('vecchio'));
      final client = clientFor(server);
      await expectLater(
        client.putBytesAtomically(
          WebDavClient.manifestSegments,
          utf8.encode('nuovo'),
          beforeMove: () =>
              throw const WebDavException(WebDavErrorKind.localError),
        ),
        throwsA(isA<WebDavException>()),
      );
      expect(
        utf8.decode(server.fileBytes([...baseSegments, 'manifest.json'])!),
        'vecchio',
      );
      expect(server.requests.where((r) => r.method == 'MOVE'), isEmpty);
      expect(
        server.allPaths.where((path) => path.contains('.scripta-tmp-')),
        isEmpty,
      );
    });
    test('beforeMove dopo checkDestination: precondizione prima', () async {
      final server = seeded();
      server.seedFile([...baseSegments, 'manifest.json'], utf8.encode('x'));
      var beforeMoveCalled = false;
      await expectLater(
        clientFor(server).putBytesAtomically(
          WebDavClient.manifestSegments,
          utf8.encode('nuovo'),
          ifNoneMatchStar: true,
          beforeMove: () => beforeMoveCalled = true,
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.preconditionFailed,
          ),
        ),
      );
      expect(beforeMoveCalled, isFalse);
      expect(server.requests.where((r) => r.method == 'MOVE'), isEmpty);
    });
  });

  group('root candidate', () {
    WebDavManifest emptyManifest() => const WebDavManifest(
      vaultId: '11111111-1111-4111-8111-111111111111',
      generation: 1,
      prevManifestSha256: null,
      generatedAt: 1000,
      folders: [],
      notes: [],
      attachments: [],
      ordering: null,
    );

    test(
      'cartella precisa con manifest vince su URL+Scripta da creare',
      () async {
        final server = FakeWebDavServer();
        server.seedCollection(['dav']);
        server.seedFile(['dav', 'manifest.json'], emptyManifest().encode());
        final target = await resolveWebDavTarget(
          url: 'https://dav.example.com/dav',
          username: 'user',
          password: 'app-password',
          httpClientFactory: () => server.client,
        );
        expect(target.url, 'https://dav.example.com/dav');
        expect(target.folder, 'dav');
        expect(target.manifest, isNotNull);
      },
    );

    test('root senza segmenti: folder = host', () async {
      final server = FakeWebDavServer();
      server.seedFile(['manifest.json'], emptyManifest().encode());
      final target = await resolveWebDavTarget(
        url: 'https://dav.example.com',
        username: 'user',
        password: 'app-password',
        httpClientFactory: () => server.client,
      );
      expect(target.folder, 'dav.example.com');
      expect(target.manifest, isNotNull);
    });

    test(
      'errore fatale su candidato successivo non scarta successo valido',
      () async {
        final server = FakeWebDavServer();
        server.seedCollection(['dav', 'Scripta']);
        // La radice esatta risponde 401: il candidato URL+cartella
        // già valido deve restare il target.
        server.intercept = (request) =>
            request.url.path == '/dav' ? http.Response('', 401) : null;
        final target = await resolveWebDavTarget(
          url: 'https://dav.example.com/dav',
          username: 'user',
          password: 'app-password',
          httpClientFactory: () => server.client,
        );
        expect(target.url, 'https://dav.example.com/dav/Scripta');
      },
    );

    test('manifest formato futuro su altro candidato: fail-closed', () async {
      final server = FakeWebDavServer();
      server.seedCollection(['dav', 'Scripta']);
      final future = jsonDecode(
        utf8.decode(emptyManifest().encode()),
      ) as Map<String, dynamic>;
      future['format'] = 99;
      server.seedFile([
        'dav',
        'manifest.json',
      ], utf8.encode(jsonEncode(future)));
      await expectLater(
        resolveWebDavTarget(
          url: 'https://dav.example.com/dav',
          username: 'user',
          password: 'app-password',
          httpClientFactory: () => server.client,
        ),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.unsupportedFormat,
          ),
        ),
      );
    });

    test('manifest illeggibile su altro candidato: fail-closed', () async {
      final server = FakeWebDavServer();
      server.seedCollection(['dav', 'Scripta']);
      server.seedFile(['dav', 'manifest.json'], utf8.encode('{rotto'));
      await expectLater(
        resolveWebDavTarget(
          url: 'https://dav.example.com/dav',
          username: 'user',
          password: 'app-password',
          httpClientFactory: () => server.client,
        ),
        throwsA(isA<WebDavConnectException>()),
      );
    });

    test(
      'root exact con file senza manifest: fail-closed se altro valido',
      () async {
        final server = FakeWebDavServer();
        server.seedCollection(['dav', 'Scripta']);
        server.seedFile([
          'dav',
          'notes',
          '00000000-0000-4000-8000-000000000002.md',
        ], utf8.encode('nota'));
        await expectLater(
          resolveWebDavTarget(
            url: 'https://dav.example.com/dav',
            username: 'user',
            password: 'app-password',
            httpClientFactory: () => server.client,
          ),
          throwsA(
            isA<WebDavConnectException>().having(
              (e) => e.error,
              'error',
              WebDavConnectError.manifestMissingWithFiles,
            ),
          ),
        );
      },
    );

    test(
      'prev 503 in anteprima: errore vero, non manifest illeggibile',
      () async {
        final server = seeded();
        server.seedFile([
          ...baseSegments,
          'manifest.json',
        ], utf8.encode('{rotto'));
        server.intercept = (request) =>
            request.url.path.endsWith('/manifest.prev.json')
            ? http.Response('', 503)
            : null;
        await expectLater(
          resolveWebDavTarget(
            url: baseUrl,
            username: 'user',
            password: 'app-password',
            httpClientFactory: () => server.client,
          ),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.kind,
              'kind',
              WebDavErrorKind.serverError,
            ),
          ),
        );
      },
    );

    test('URL che termina con la cartella non la annida', () {
      final candidates = webDavUrlCandidates(
        'https://dav.example.com/dav/Scripta',
        'user',
      );
      expect(candidates.any((c) => c.endsWith('/Scripta/Scripta')), isFalse);
    });
  });

  group('preview requiresConfirmation', () {
    WebDavConnectPreview preview({
      bool unknown = false,
      bool memoryOnly = false,
      bool recovered = false,
      int noteBytes = 0,
      int attachmentBytes = 0,
    }) => WebDavConnectPreview(
      host: 'cloud.example.com',
      folder: 'Scripta',
      isUnencryptedHttp: false,
      memoryOnlyCredentials: memoryOnly,
      localNoteCount: 0,
      remoteNoteCount: 1,
      remoteHasUnknownFiles: unknown,
      remoteEmpty: false,
      vaultMismatch: false,
      requiresAccountSwitchWipe: false,
      manifestRecoveredFromPrev: recovered,
      remoteNoteBytes: noteBytes,
      remoteAttachmentBytes: attachmentBytes,
    );

    test('avvisi allineati: unknown/memoryOnly/recovered confermano', () {
      expect(preview().requiresConfirmation, isFalse);
      expect(preview(unknown: true).requiresConfirmation, isTrue);
      expect(preview(memoryOnly: true).requiresConfirmation, isTrue);
      expect(preview(recovered: true).requiresConfirmation, isTrue);
    });

    test('soglia totale >256MiB, somme saturate', () {
      const threshold = kWebDavPreviewConfirmationBytesThreshold;
      expect(preview(noteBytes: threshold).requiresConfirmation, isFalse);
      expect(
        preview(noteBytes: threshold, attachmentBytes: 1).requiresConfirmation,
        isTrue,
      );
      final huge = preview(
        noteBytes: 9223372036854775807,
        attachmentBytes: 9223372036854775807,
      );
      expect(huge.remoteTotalBytes, 9223372036854775807);
      expect(huge.requiresConfirmation, isTrue);
      expect(saturatingByteSum([5, -1, 7]), 12);
    });
  });
}
