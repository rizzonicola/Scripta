import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/features/sync/webdav/webdav_client.dart'
    show WebDavEntry;
import 'package:scripta/features/sync/webdav/webdav_etag.dart';
import 'package:scripta/features/sync/webdav/webdav_merge.dart'
    show WebDavRemoteFileFingerprint;
import 'package:scripta/features/sync/webdav/webdav_state_store.dart'
    show WebDavRemoteFileState;

/// Regressione bug ETag WsgiDAV/mod_dav: header `ETag` virgolettato,
/// `DAV:getetag` PROPFIND senza virgolette. La forma canonica unica
/// deve far coincidere le due forme senza rafforzare i deboli e
/// senza far collidere ETag diversi.
void main() {
  group('normalizeETag: forme valide', () {
    test('virgolettato, nudo e spazi esterni coincidono', () {
      expect(normalizeETag('"abc-123"'), '"abc-123"');
      expect(normalizeETag('abc-123'), '"abc-123"');
      expect(normalizeETag('  "abc-123"  '), '"abc-123"');
      expect(normalizeETag('\tabc-123 '), '"abc-123"');
      // Opaco inode-mtime-size stile WsgiDAV.
      expect(normalizeETag('12345-1700000000-42'), '"12345-1700000000-42"');
      expect(normalizeETag('""'), '""');
    });

    test('debole resta debole in ogni forma, mai rafforzato', () {
      expect(normalizeETag('W/"abc"'), 'W/"abc"');
      expect(normalizeETag('W/abc'), 'W/"abc"');
      expect(normalizeETag('W/ "abc"'), 'W/"abc"');
      expect(normalizeETag(' w/abc '), 'W/"abc"');
      expect(strongETagOrNull('W/abc'), isNull);
      expect(strongETagOrNull('W/"abc"'), isNull);
      expect(sameETag('W/abc', '"abc"'), isFalse);
    });

    test('assente/vuoto = null', () {
      expect(normalizeETag(null), isNull);
      expect(normalizeETag(''), isNull);
      expect(normalizeETag('   '), isNull);
      expect(strongETagOrNull(null), isNull);
      expect(strongETagOrNull(''), isNull);
      expect(sameETag(null, ''), isTrue);
      expect(sameETag(null, '"abc"'), isFalse);
    });
  });

  group('normalizeETag: malformati preservati, mai precondizione', () {
    test('spazi interni, virgolette interne/escape non riparati', () {
      for (final malformed in [
        '"con spazio"',
        'con spazio',
        '"a"b"',
        r'"a\"b"',
        '"abc',
        'abc"',
        // Singola virgoletta: inizia e finisce con `"` senza
        // essere una coppia; strongETagOrNull non deve lanciare
        // RangeError sulla substring (1, 0).
        '"',
        'W/',
        'W/ "con spazio"',
        '"abc" extra',
      ]) {
        expect(normalizeETag(malformed), malformed, reason: malformed);
        expect(strongETagOrNull(malformed), isNull, reason: malformed);
      }
    });

    test('ETag diversi non collidono per normalizzazione', () {
      // Virgolette singole sono opaco, non delimitatori.
      expect(normalizeETag("'abc'"), '"\'abc\'"');
      expect(sameETag("'abc'", 'abc'), isFalse);
      // Opaco che contiene davvero W/ resta forte se virgolettato.
      expect(normalizeETag('"W/abc"'), '"W/abc"');
      expect(strongETagOrNull('"W/abc"'), '"W/abc"');
      expect(sameETag('"W/abc"', 'W/abc'), isFalse);
      expect(sameETag('abc', 'abd'), isFalse);
      expect(sameETag('"a b"', '"ab"'), isFalse);
      expect(sameETag('""', null), isFalse);
    });

    test('singola virgoletta: nessun crash via hasStrong*', () {
      expect(normalizeETag(' " '), '"');
      expect(strongETagOrNull('"'), isNull);
      expect(
        const WebDavEntry(
          segments: ['n.md'],
          isCollection: false,
          etag: '"',
        ).hasStrongETag,
        isFalse,
      );
      expect(const WebDavRemoteFileState(etag: '"').hasStrongEtag, isFalse);
    });

    test('opaco non-ASCII: fingerprint sì, precondizione no', () {
      // getetag Unicode e forma virgolettata coincidono come
      // fingerprint, ma l'opaco non va in If-Match: la codifica
      // header di quei caratteri non è certa.
      expect(normalizeETag('café'), '"café"');
      expect(sameETag('café', '"café"'), isTrue);
      expect(sameETag('café', 'cafe'), isFalse);
      expect(strongETagOrNull('café'), isNull);
      expect(strongETagOrNull('"café"'), isNull);
      expect(const WebDavRemoteFileState(etag: 'café').hasStrongEtag, isFalse);
      // NBSP è contenuto opaco, non whitespace da trim: ai bordi
      // non collassa su `abc`, dentro non diventa forte.
      expect(normalizeETag('\u00A0abc\u00A0'), '"\u00A0abc\u00A0"');
      expect(sameETag('\u00A0abc', 'abc'), isFalse);
      expect(strongETagOrNull('\u00A0abc\u00A0'), isNull);
      expect(strongETagOrNull('a\u00A0b'), isNull);
      // Il whitespace ASCII esterno resta rimosso.
      expect(normalizeETag('\r\n abc \t'), '"abc"');
    });

    test('strongETagOrNull: nudo virgolettato, tetto lunghezza', () {
      expect(strongETagOrNull('abc'), '"abc"');
      expect(strongETagOrNull(' "abc" '), '"abc"');
      expect(strongETagOrNull('"${'x' * 254}"'), '"${'x' * 254}"');
      expect(strongETagOrNull('"${'x' * 255}"'), isNull);
      expect(strongETagOrNull('x' * 255), isNull);
      // Oltre tetto resta confrontabile come fingerprint.
      expect(normalizeETag('x' * 300), '"${'x' * 300}"');
    });

    test('tetto ingestione 512/controlli: null, mai troncato', () {
      // Confine: forma canonica esattamente 512 ammessa, oltre null.
      expect(normalizeETag('"${'x' * 510}"'), '"${'x' * 510}"');
      expect(normalizeETag('x' * 510), '"${'x' * 510}"');
      expect(normalizeETag('"${'x' * 511}"'), isNull);
      expect(normalizeETag('x' * 511), isNull);
      expect(normalizeETag('W/"${'x' * 508}"'), 'W/"${'x' * 508}"');
      expect(normalizeETag('W/"${'x' * 509}"'), isNull);
      expect(normalizeETag('x' * 600), isNull);
      // Controlli interni: null anche se corti/malformati.
      for (final bad in ['"e\x01x"', 'e\x7fx', '"con\tcontrollo"', 'e\x00']) {
        expect(normalizeETag(bad), isNull, reason: bad.codeUnits.toString());
        expect(strongETagOrNull(bad), isNull);
      }
      // hasStrongEtag allineato: enorme/controlli mai forte.
      expect(WebDavRemoteFileState(etag: 'x' * 600).hasStrongEtag, isFalse);
      expect(
        const WebDavRemoteFileState(etag: '"e\x01x"').hasStrongEtag,
        isFalse,
      );
      // Legacy da JSON: enorme azzerato, e mai ripersistito.
      expect(WebDavRemoteFileState.fromJson({'e': 'x' * 600})!.etag, isNull);
      expect(WebDavRemoteFileState.fromJson({'e': '"e\x01x"'})!.etag, isNull);
      expect(WebDavRemoteFileState(etag: 'x' * 600).toJson(), isEmpty);
      expect(const WebDavRemoteFileState(etag: '"e\x01x"').toJson(), isEmpty);
    });
  });

  group('fingerprint e stato base', () {
    test('fingerprint: nudo vs virgolettato non è modifica esterna', () {
      const base = WebDavRemoteFileFingerprint(
        etag: '"etag-1"',
        sizeBytes: 10,
        mtimeMillis: 1000,
      );
      const propfind = WebDavRemoteFileFingerprint(
        etag: 'etag-1',
        sizeBytes: 10,
        mtimeMillis: 1000,
      );
      expect(propfind.differsFrom(base), isFalse);
      const changed = WebDavRemoteFileFingerprint(
        etag: 'etag-2',
        sizeBytes: 10,
        mtimeMillis: 1000,
      );
      expect(changed.differsFrom(base), isTrue);
      const weak = WebDavRemoteFileFingerprint(
        etag: 'W/etag-1',
        sizeBytes: 10,
        mtimeMillis: 1000,
      );
      expect(weak.differsFrom(base), isTrue);
    });

    test('stato: forma nuda salvata migra a canonica in JSON', () {
      final loaded = WebDavRemoteFileState.fromJson({'e': 'etag-1', 's': 3});
      expect(loaded!.etag, '"etag-1"');
      expect(loaded.hasStrongEtag, isTrue);
      expect(const WebDavRemoteFileState(etag: 'etag-1').toJson(), {
        'e': '"etag-1"',
      });
      expect(
        const WebDavRemoteFileState(etag: 'etag-1'),
        const WebDavRemoteFileState(etag: '"etag-1"'),
      );
      expect(
        const WebDavRemoteFileState(etag: 'etag-1').hashCode,
        const WebDavRemoteFileState(etag: '"etag-1"').hashCode,
      );
      expect(
        const WebDavRemoteFileState(etag: 'W/etag-1').hasStrongEtag,
        isFalse,
      );
      expect(
        const WebDavRemoteFileState(etag: '"con spazio"').hasStrongEtag,
        isFalse,
      );
      expect(WebDavRemoteFileState.fromJson({'e': '  '})!.etag, isNull);
    });
  });
}
