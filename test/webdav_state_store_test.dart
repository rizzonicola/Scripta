import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/sync_meta_dao.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:scripta/features/sync/webdav/webdav_state_store.dart';

WebDavSyncState _sampleState() {
  final state = WebDavSyncState(
    vaultId: 'vault-1',
    manifestHash: 'abc123',
    manifestGeneration: 42,
    manifestGeneratedAt: 1798771468000,
    capabilities: const WebDavServerCapabilities(
      preconditionsSupported: false,
      quotaUsedBytes: 1024,
      checkedAtMillis: 1000,
    ),
  );
  state.setBase(
    WebDavEntityKind.note,
    'n1',
    const WebDavEntityBase(
      hash: 'hash-n1',
      updatedAt: 2000,
      contentUpdatedAt: 1500,
    ),
  );
  state.setBase(
    WebDavEntityKind.folder,
    'f1',
    const WebDavEntityBase(
      hash: 'hash-f1',
      updatedAt: 2100,
      contentUpdatedAt: 2100,
    ),
  );
  state.files['notes/n1.md'] = const WebDavRemoteFileState(
    etag: '"etag-1"',
    size: 123,
    mtimeMillis: 3000,
  );
  state.files['manifest.json'] = const WebDavRemoteFileState(etag: 'W/"weak"');
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    AppDatabase.debugDatabasePathOverride = p.join(
      Directory.systemTemp.path,
      'scripta_webdav_state_${DateTime.now().microsecondsSinceEpoch}.db',
    );
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
  });

  test('stato assente = stato vuoto', () async {
    final store = WebDavStateStore(identityKey: 'https://a.example|mario');
    final state = await store.load();
    expect(state.isEmpty, isTrue);
    expect(state.vaultId, isNull);
  });

  test('roundtrip completo: base, file, manifest, vault, capacità', () async {
    final store = WebDavStateStore(identityKey: 'https://a.example|mario');
    await store.save(_sampleState());

    final loaded = await store.load();
    expect(loaded.vaultId, 'vault-1');
    expect(loaded.manifestHash, 'abc123');
    expect(loaded.manifestGeneration, 42);
    expect(loaded.manifestGeneratedAt, 1798771468000);
    expect(loaded.capabilities?.preconditionsSupported, isFalse);
    expect(loaded.capabilities?.quotaUsedBytes, 1024);
    expect(loaded.capabilities?.quotaAvailableBytes, isNull);
    expect(loaded.capabilities?.quotaKnown, isTrue);
    expect(
      loaded.baseFor(WebDavEntityKind.note, 'n1'),
      const WebDavEntityBase(
        hash: 'hash-n1',
        updatedAt: 2000,
        contentUpdatedAt: 1500,
      ),
    );
    expect(loaded.baseFor(WebDavEntityKind.note, 'f1'), isNull);
    expect(loaded.files['notes/n1.md']?.etag, '"etag-1"');
    expect(loaded.files['notes/n1.md']?.hasStrongEtag, isTrue);
    expect(loaded.files['manifest.json']?.hasStrongEtag, isFalse);
  });

  test('segmentazione per identità: stati indipendenti', () async {
    final a = WebDavStateStore(identityKey: 'https://a.example|mario');
    final b = WebDavStateStore(identityKey: 'https://a.example|luigi');
    await a.save(_sampleState());

    expect((await b.load()).isEmpty, isTrue);
    await b.save(WebDavSyncState(vaultId: 'vault-b'));
    expect((await a.load()).vaultId, 'vault-1');
    expect((await b.load()).vaultId, 'vault-b');
  });

  test('forCredentials segmenta anche per cartella', () async {
    const base = StoredWebDavCredentials(
      url: 'https://cloud.example.com/dav',
      username: 'mario',
      appPassword: 'secret',
      folder: 'Scripta',
    );
    const otherFolder = StoredWebDavCredentials(
      url: 'https://cloud.example.com/dav',
      username: 'mario',
      appPassword: 'secret',
      folder: 'Altro',
    );
    await WebDavStateStore.forCredentials(base).save(_sampleState());

    expect(
      (await WebDavStateStore.forCredentials(otherFolder).load()).isEmpty,
      isTrue,
    );
    expect(
      (await WebDavStateStore.forCredentials(
        otherFolder,
        includeFolder: false,
      ).load()).isEmpty,
      isTrue,
      reason: 'chiave senza cartella diversa da quella con cartella',
    );
  });

  test('forCredentials segmenta per cartella normalizzata/default', () async {
    StoredWebDavCredentials creds(String folder) => StoredWebDavCredentials(
      url: 'https://cloud.example.com/dav',
      username: 'mario',
      appPassword: 'secret',
      folder: folder,
    );

    // Spazi ai bordi: stesso segmento della forma normalizzata salvata.
    await WebDavStateStore.forCredentials(creds('  Scripta  '))
        .save(_sampleState());
    expect(
      (await WebDavStateStore.forCredentials(creds('Scripta')).load()).vaultId,
      'vault-1',
    );

    // Vuota/solo spazi: segmento della cartella di default.
    await WebDavStateStore.forCredentials(creds('')).reset();
    expect(
      (await WebDavStateStore.forCredentials(creds('Scripta')).load()).isEmpty,
      isTrue,
    );
    await WebDavStateStore.forCredentials(creds('   '))
        .save(WebDavSyncState(vaultId: 'vault-default'));
    expect(
      (await WebDavStateStore.forCredentials(
        creds(StoredWebDavCredentials.defaultFolder),
      ).load()).vaultId,
      'vault-default',
    );
  });

  test('reset selettivo: cursore e identità backend intatti', () async {
    final dao = SyncMetaDao();
    await dao.setSyncCursor(9999);
    await dao.setAccountIdentity('https://notes.example|u1');
    final store = WebDavStateStore(identityKey: 'https://a.example|mario');
    final other = WebDavStateStore(identityKey: 'https://b.example|mario');
    await store.save(_sampleState());
    await other.save(WebDavSyncState(vaultId: 'vault-other'));

    await store.reset();

    expect((await store.load()).isEmpty, isTrue);
    expect((await other.load()).vaultId, 'vault-other');
    expect(await dao.getSyncCursor(), 9999);
    expect(await dao.getAccountIdentity(), 'https://notes.example|u1');
  });

  test('resetAll rimuove solo le identità WebDAV', () async {
    final dao = SyncMetaDao();
    await dao.setSyncCursor(777);
    await WebDavStateStore(identityKey: 'a|1').save(_sampleState());
    await WebDavStateStore(identityKey: 'b|2').save(_sampleState());

    final removed = await WebDavStateStore.resetAll();

    expect(removed, 2);
    expect(await dao.getSyncCursor(), 777);
    expect((await WebDavStateStore(identityKey: 'a|1').load()).isEmpty, isTrue);
  });

  test('save dentro transazione del chiamante', () async {
    final db = await AppDatabase.instance.db;
    final store = WebDavStateStore(identityKey: 'https://a.example|mario');

    await db.transaction((txn) async {
      await store.save(_sampleState(), executor: txn);
    });
    expect((await store.load()).vaultId, 'vault-1');

    // Rollback: lo stato non deve cambiare.
    try {
      await db.transaction((txn) async {
        await store.save(WebDavSyncState(vaultId: 'vault-x'), executor: txn);
        throw StateError('rollback');
      });
    } on StateError {
      // atteso
    }
    expect((await store.load()).vaultId, 'vault-1');
  });

  test(
    'stato corrotto o futuro: FormatException, non vuoto silenzioso',
    () async {
      final dao = SyncMetaDao();
      final store = WebDavStateStore(identityKey: 'https://a.example|mario');
      await store.save(_sampleState());

      // Corrompe il valore grezzo sotto la chiave segmentata.
      final db = await AppDatabase.instance.db;
      await db.update('sync_meta', {'value': '{broken'});
      await expectLater(store.load(), throwsFormatException);

      await db.update('sync_meta', {'value': '{"v":99}'});
      await expectLater(store.load(), throwsFormatException);

      // Campi di fiducia presenti ma di tipo errato: mai trattati come assenti.
      for (final raw in [
        '{"vault_id":"v1"}', // v assente
        '{"v":"1","vault_id":"v1"}', // v tipo errato
        '{"v":1.0,"vault_id":"v1"}', // v double, non intero 1
        '{"v":1,"vault_id":42}',
        '{"v":1,"vault_id":""}',
        '{"v":1,"vault_id":"   "}', // solo spazi
        '{"v":1,"manifest_hash":"   "}',
        // Contenitori presenti ma di tipo errato: non vuoti silenziosi.
        '{"v":1,"base":[]}',
        '{"v":1,"base":"x"}',
        '{"v":1,"files":[]}',
        '{"v":1,"files":42}',
        '{"v":1,"capabilities":42}',
        '{"v":1,"capabilities":"x"}',
        '{"v":1,"manifest_hash":42}',
        '{"v":1,"manifest_generation":"42"}',
        '{"v":1,"manifest_generation":-1}',
        '{"v":1,"manifest_generated_at":-5}',
      ]) {
        await db.update('sync_meta', {'value': raw});
        await expectLater(
          store.load(),
          throwsFormatException,
          reason: 'stato da rifiutare: $raw',
        );
      }

      // Reset esplicito resta possibile anche con stato corrotto.
      await store.reset();
      expect((await store.load()).isEmpty, isTrue);
      expect(await dao.getSyncCursor(), 0);
    },
  );

  test('voci malformate scartate, resto dello stato valido', () {
    final state = WebDavSyncState.fromJsonString(
      '{"v":1,"vault_id":"v1","base":{"note:ok":{"h":"h","u":1,"c":2},'
      '"note:bad":{"h":3},"note:legacy":{"h":"h2","u":5}},'
      '"files":{"notes/a.md":{"e":"\\"x\\"","s":"no"}}}',
    );
    expect(state.vaultId, 'v1');
    expect(state.base.keys, containsAll(['note:ok', 'note:legacy']));
    expect(state.base.containsKey('note:bad'), isFalse);
    // contentUpdatedAt assente ricade su updatedAt.
    expect(state.baseFor(WebDavEntityKind.note, 'legacy')?.contentUpdatedAt, 5);
    expect(state.files['notes/a.md']?.size, isNull);
  });

  test('validazione voci: hash/timestamp/etag/quota/traversal', () {
    final state = WebDavSyncState.fromJsonString(
      jsonEncode({
        'v': 1,
        'capabilities': {'pre': true, 'qu': -10, 'qa': 500, 'at': -1},
        'base': {
          'note:empty-hash': {'h': '', 'u': 1, 'c': 1},
          'note:neg': {'h': 'h', 'u': -1, 'c': 1},
          'note:neg-content': {'h': 'h', 'u': 1, 'c': -1},
          'sconosciuto:x': {'h': 'h', 'u': 1, 'c': 1},
          'note:ok': {'h': 'h', 'u': 1, 'c': 1},
        },
        'files': {
          '../evil.md': {'e': '"x"'},
          'notes/../../evil.md': {'e': '"x"'},
          '/assoluto.md': {'e': '"x"'},
          r'notes\win.md': {'e': '"x"'},
          'notes//doppio.md': {'e': '"x"'},
          'notes/ok.md': {'e': '', 's': -3, 'm': -2},
        },
      }),
    );
    expect(state.base.keys, ['note:ok']);
    expect(state.files.keys, ['notes/ok.md']);
    expect(state.files['notes/ok.md']?.etag, isNull);
    expect(state.files['notes/ok.md']?.size, isNull);
    expect(state.files['notes/ok.md']?.mtimeMillis, isNull);
    expect(state.capabilities?.quotaUsedBytes, isNull);
    expect(state.capabilities?.quotaAvailableBytes, 500);
    expect(state.capabilities?.checkedAtMillis, isNull);
  });

  test(
    'guardie DAO: chiavi riservate e prefissi pericolosi rifiutati',
    () async {
      final dao = SyncMetaDao();
      await dao.setSyncCursor(1234);
      for (final key in [
        'last_synced_at',
        'account_identity',
        'local_library_v1',
        'senza-namespace',
        '',
      ]) {
        await expectLater(dao.getMetaValue(key), throwsArgumentError);
        await expectLater(dao.setMetaValue(key, 'x'), throwsArgumentError);
        await expectLater(dao.deleteMetaValue(key), throwsArgumentError);
      }
      for (final prefix in ['', 'last_', 'account', 'local_library_v1']) {
        await expectLater(dao.deleteMetaByPrefix(prefix), throwsArgumentError);
      }
      expect(await dao.getSyncCursor(), 1234);
      // Chiave con namespace: ok.
      await dao.setMetaValue('webdav:v1:test:state', '{}');
      expect(await dao.getMetaValue('webdav:v1:test:state'), '{}');
    },
  );

  test('resetAll rimuove anche stato di versioni future', () async {
    final dao = SyncMetaDao();
    await dao.setSyncCursor(555);
    await WebDavStateStore(identityKey: 'a|1').save(_sampleState());
    await dao.setMetaValue('webdav:v99:future:state', '{"v":99}');

    final removed = await WebDavStateStore.resetAll();

    expect(removed, 2);
    expect(await dao.getSyncCursor(), 555);
    expect(await dao.getMetaValue('webdav:v99:future:state'), isNull);
  });

  test('storia parziale: ogni marcatore senza vault+hash è incoerente', () {
    WebDavSyncState parse(String raw) => WebDavSyncState.fromJsonString(raw);
    // Nessuna storia: primo sync/ripresa legittima. Le sole capacità
    // non sono storia.
    for (final raw in [
      '{"v":1}',
      '{"v":1,"base":{},"files":{}}',
      '{"v":1,"capabilities":{"pre":true}}',
    ]) {
      final state = parse(raw);
      expect(state.hasSyncHistory, isFalse, reason: raw);
      expect(state.hasPartialHistory, isFalse, reason: raw);
      expect(state.isEmpty, isTrue, reason: raw);
    }
    // Storia sana: vault+hash insieme, anche con base vuota
    // (libreria vuota sincronizzata) e campi legacy assenti.
    for (final raw in [
      '{"v":1,"vault_id":"v1","manifest_hash":"h1","base":{}}',
      '{"v":1,"vault_id":"v1","manifest_hash":"h1",'
          '"manifest_generation":5,"base":{},"files":{}}',
    ]) {
      final state = parse(raw);
      expect(state.hasSyncHistory, isTrue, reason: raw);
      expect(state.hasPartialHistory, isFalse, reason: raw);
    }
    // Parziali: qualsiasi marcatore di storia senza vault o senza
    // hash manifest (un sync riuscito li scrive sempre insieme).
    for (final raw in [
      '{"v":1,"manifest_hash":"h1","manifest_generation":5,"base":{}}',
      '{"v":1,"vault_id":"v1"}',
      '{"v":1,"manifest_generation":5}',
      '{"v":1,"manifest_prev_hash":"hp"}',
      '{"v":1,"manifest_generated_at":1234}',
      '{"v":1,"base":{"note:n1":{"h":"h","u":1,"c":1}},"files":{}}',
      '{"v":1,"base":{},"files":{"notes/n1.md":{"s":3}}}',
      '{"v":1,"base":{},"files":{},'
          '"ordering":{"version":1,"updated_at":1,"device_id":"d1",'
          '"data":{},"data_hash":"oh"}}',
      '{"v":1,"vault_id":"v1","base":{"note:n1":{"h":"h","u":1,"c":1}}}',
    ]) {
      final state = parse(raw);
      expect(state.hasSyncHistory, isTrue, reason: raw);
      expect(state.hasPartialHistory, isTrue, reason: raw);
      expect(state.isEmpty, isFalse, reason: raw);
    }
  });

  test('load dentro transazione del chiamante', () async {
    final db = await AppDatabase.instance.db;
    final store = WebDavStateStore(identityKey: 'https://a.example|mario');
    await store.save(_sampleState());
    final loaded = await db.transaction((txn) => store.load(executor: txn));
    expect(loaded.vaultId, 'vault-1');
  });
}
