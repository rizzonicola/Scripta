// Guardie anti-perdita-dati della bonifica 2026-12-28:
// DATA-04/SEC-06 (full_resync sopra soglia), DATA-01/UX-01 (conferma prima
// del wipe per cambio account), SEC-03 (binding token↔server), SEC-04
// (identità del refresh), SEC-05 (plausibilità server_time), UX-05 (esito
// sync iniziale visibile dopo il login).

import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/core/database/folders_dao.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/database/sync_meta_dao.dart';
import 'package:scripta/core/services/secure_storage_service.dart';
import 'package:scripta/features/notes/providers/notes_provider.dart';
import 'package:scripta/features/sync/models/sync_config.dart';
import 'package:scripta/features/sync/providers/sync_provider.dart';
import 'package:scripta/features/sync/services/sync_api_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemorySecureStorage extends SecureStorageService {
  final Map<String, String> _memory = {};

  _MemorySecureStorage() : super(null);

  @override
  Future<void> saveServerUrl(String url) async => _memory['url'] = url;

  @override
  Future<String?> getServerUrl() async => _memory['url'];

  @override
  Future<String?> getUsername() async => _memory['user'];

  @override
  Future<void> saveUserId(String userId) async => _memory['uid'] = userId;

  @override
  Future<String?> getUserId() async => _memory['uid'];

  @override
  Future<void> clearAuth({bool includeWebDav = true}) async => _memory.clear();

  @override
  Future<StoredSession?> getSession() async {
    final token = _memory['token'];
    final url = _memory['url'];
    final uid = _memory['uid'];
    if (token == null ||
        token.isEmpty ||
        url == null ||
        url.isEmpty ||
        uid == null ||
        uid.isEmpty) {
      return null;
    }
    return StoredSession(
      token: token,
      refreshToken: _memory['refresh'] ?? '',
      serverUrl: url,
      username: _memory['user'] ?? '',
      userId: uid,
    );
  }

  @override
  Future<void> saveSession(StoredSession session) async {
    _memory['token'] = session.token;
    _memory['refresh'] = session.refreshToken;
    _memory['url'] = session.serverUrl;
    _memory['user'] = session.username;
    _memory['uid'] = session.userId;
  }
}

class _Reply {
  _Reply(this.status, this.body);
  final int status;
  final Map<String, Object?> body;
}

Map<String, Object?> _syncBody({
  int serverTime = 1000,
  bool fullResync = false,
  List<Object?> folders = const [],
  List<Object?> notes = const [],
  List<Object?>? attachments,
  Map<String, Object?>? caps,
}) => {
  'server_time': serverTime,
  'full_resync': fullResync,
  'folders': folders,
  'notes': notes,
  'attachments': ?attachments,
  'caps': ?caps,
};

Map<String, Object?> _remoteNote(String id, {int updatedAt = 1000}) => {
  'id': id,
  'title': 't-$id',
  'content': 'contenuto-$id',
  'folder_id': null,
  'is_favorite': false,
  'is_pinned': false,
  'order_index': 0,
  'created_at': 1,
  'updated_at': updatedAt,
  'deleted_at': null,
};

Map<String, Object?> _remoteAttachment(String id) => {
  'id': id,
  'name': 'file-$id.pdf',
  'folder_id': null,
  'kind': 'pdf',
  'mime': 'application/pdf',
  'size_bytes': 5,
  'sha256': 'aabbcc',
  'is_favorite': false,
  'is_pinned': false,
  'created_at': 1,
  'updated_at': 1000,
  'deleted_at': null,
};

class _Server {
  int syncCalls = 0;
  int refreshCalls = 0;
  final List<Uri> logoutUris = [];
  final List<_Reply> syncScript = [];

  /// Username per cui la login risponde 401.
  String? failLoginFor;

  /// user_id restituito dal refresh (default: stesso account A).
  String refreshUserId = 'uid-A';

  late final http.Client client = MockClient(_handle);

  Future<http.Response> _handle(http.Request request) async {
    const json200 = {'content-type': 'application/json'};
    final path = request.url.path;

    if (path == '/api/v1/auth/login') {
      final body = json.decode(request.body) as Map<String, dynamic>;
      final username = body['username'] as String;
      if (username == failLoginFor) {
        return http.Response(
          json.encode({'error': 'credenziali errate'}),
          401,
          headers: json200,
        );
      }
      return http.Response(
        json.encode({
          'token': 'token-$username',
          'refresh_token': 'refresh-$username',
          'expires_at': 4102444800,
          'user_id': 'uid-$username',
          'username': username,
        }),
        200,
        headers: json200,
      );
    }
    if (path == '/api/v1/auth/refresh') {
      refreshCalls++;
      return http.Response(
        json.encode({
          'token': 'token-rinnovato',
          'refresh_token': 'refresh-rinnovato',
          'expires_at': 4102444800,
          'user_id': refreshUserId,
          'username': 'A',
        }),
        200,
        headers: json200,
      );
    }
    if (path == '/api/v1/auth/logout') {
      logoutUris.add(request.url);
      return http.Response('', 200);
    }
    if (path == '/api/v1/user/settings') {
      if (request.method == 'PUT') {
        return http.Response(request.body, 200, headers: json200);
      }
      return http.Response(
        json.encode({
          'theme': 'dark',
          'color_scheme': 'dark_teal',
          'language': 'it',
          'font_family': 'Inter',
          'font_size': 16,
          'line_spacing': 1.6,
          'layout': 'split',
        }),
        200,
        headers: json200,
      );
    }
    if (path == '/api/v1/sync') {
      syncCalls++;
      final reply = syncScript.isNotEmpty
          ? syncScript.removeAt(0)
          : _Reply(200, _syncBody());
      return http.Response(
        json.encode(reply.body),
        reply.status,
        headers: json200,
      );
    }
    return http.Response('not found', 404);
  }
}

class _ThrowingCursorDao extends SyncMetaDao {
  bool throwOnCursor = false;

  @override
  Future<int> getSyncCursor() async {
    if (throwOnCursor) throw StateError('sync_meta illeggibile');
    return super.getSyncCursor();
  }
}

class _Harness {
  _Harness(this.server, {SyncMetaDao? syncMetaDao}) {
    container = ProviderContainer(
      overrides: [
        syncProvider.overrideWith(
          (ref) => SyncNotifier(
            ref,
            SyncApiService(server.client),
            storage,
            syncMetaDao: syncMetaDao,
            retryWait: (d) async {},
          ),
        ),
      ],
    );
    notifier = container.read(syncProvider.notifier);
  }

  final _Server server;
  final storage = _MemorySecureStorage();
  late final ProviderContainer container;
  late final SyncNotifier notifier;

  Future<bool> login(
    String username, {
    AccountSwitchConfirmation? confirmAccountSwitch,
  }) async {
    await notifier.initialized;
    final ok = await notifier.login(
      serverUrl: 'http://localhost:8080',
      username: username,
      password: 'pw',
      confirmAccountSwitch: confirmAccountSwitch,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    return ok;
  }
}

NoteRow _note(String id, {int updatedAt = 1000}) => NoteRow(
  id: id,
  title: 't-$id',
  content: 'contenuto-$id',
  folderId: null,
  isFavorite: false,
  isPinned: false,
  orderIndex: 0,
  createdAt: 1,
  updatedAt: updatedAt,
  deletedAt: null,
);

/// Semina [ids] e fa login: la sync iniziale le pusha e le rende pulite,
/// cursore a 1000.
Future<_Harness> _seededCleanNotes(
  _Server server,
  List<String> ids, {
  SyncMetaDao? syncMetaDao,
}) async {
  final dao = NotesDao();
  for (final id in ids) {
    await dao.upsert(_note(id));
  }
  final h = _Harness(server, syncMetaDao: syncMetaDao);
  expect(await h.login('A'), isTrue);
  expect(await dao.listDirty(), isEmpty, reason: 'note pulite dopo il push');
  expect(await SyncMetaDao().getSyncCursor(), 1000);
  return h;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = p.join(
      Directory.systemTemp.path,
      'scripta_guards_${DateTime.now().microsecondsSinceEpoch}.db',
    );
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
  });

  group('DATA-04/SEC-06: guardia full_resync', () {
    test('sopra soglia: blocca prima di applicare, retry non cancella, '
        'accettazione applica una volta', () async {
      final server = _Server();
      final h = await _seededCleanNotes(server, ['a', 'b', 'c', 'd']);
      addTearDown(h.container.dispose);
      final dao = NotesDao();

      // full_resync con 1 nota su 4 pulite (eliminerebbe il 75%) e un
      // contenuto remoto più recente per 'a': nulla deve essere applicato.
      Map<String, Object?> anomalous() => _syncBody(
        serverTime: 2000,
        fullResync: true,
        notes: [
          {..._remoteNote('a', updatedAt: 3000), 'content': 'MODIFICATO'},
        ],
      );
      server.syncScript.add(_Reply(200, anomalous()));
      expect(await h.notifier.triggerSync(), isFalse);

      final pending = h.notifier.pendingFullResync;
      expect(pending, isNotNull);
      expect(pending!.notesToDelete, 3);
      expect(pending.cleanNotes, 4);
      expect(
        h.container.read(syncProvider).lastSyncMessageKind,
        SyncMessageKind.warning,
      );
      expect(
        h.container.read(syncProvider).lastSyncMessage,
        contains('3 note'),
      );
      expect((await dao.getActive()).length, 4);
      expect(
        (await dao.getById('a'))!.content,
        'contenuto-a',
        reason: 'LWW non applicato prima della guardia',
      );
      expect(
        await SyncMetaDao().getSyncCursor(),
        1000,
        reason: 'cursore non avanzato',
      );

      // Retry senza conferma: stesso blocco, nessuna cancellazione.
      server.syncScript.add(_Reply(200, anomalous()));
      expect(await h.notifier.triggerSync(), isFalse);
      expect((await dao.getActive()).length, 4);
      expect(await SyncMetaDao().getSyncCursor(), 1000);

      // Accettazione esplicita: il giro successivo applica.
      server.syncScript.add(_Reply(200, anomalous()));
      expect(await h.notifier.acceptPendingFullResync(), isTrue);
      expect(h.notifier.pendingFullResync, isNull);
      expect((await dao.getActive()).map((n) => n.id), ['a']);
      expect((await dao.getById('a'))!.content, 'MODIFICATO');
      expect(await SyncMetaDao().getSyncCursor(), 2000);
    });

    test(
      'accettazione con DAO che lancia: false, blocco pendente intatto',
      () async {
        final server = _Server();
        final metaDao = _ThrowingCursorDao();
        final h = await _seededCleanNotes(server, [
          'a',
          'b',
          'c',
          'd',
        ], syncMetaDao: metaDao);
        addTearDown(h.container.dispose);
        Map<String, Object?> anomalous() => _syncBody(
          serverTime: 2000,
          fullResync: true,
          notes: [_remoteNote('a')],
        );
        server.syncScript.add(_Reply(200, anomalous()));
        expect(await h.notifier.triggerSync(), isFalse);
        expect(h.notifier.pendingFullResync, isNotNull);

        metaDao.throwOnCursor = true;
        expect(await h.notifier.acceptPendingFullResync(), isFalse);
        expect(
          h.notifier.pendingFullResync,
          isNotNull,
          reason: 'il blocco resta in attesa, non consumato',
        );
        expect((await NotesDao().getActive()).length, 4);

        metaDao.throwOnCursor = false;
        server.syncScript.add(_Reply(200, anomalous()));
        expect(await h.notifier.acceptPendingFullResync(), isTrue);
        expect((await NotesDao().getActive()).map((n) => n.id), ['a']);
      },
    );

    test('sotto soglia (esattamente metà): comportamento invariato', () async {
      final server = _Server();
      final h = await _seededCleanNotes(server, ['a', 'b', 'c', 'd']);
      addTearDown(h.container.dispose);

      server.syncScript.add(
        _Reply(
          200,
          _syncBody(
            serverTime: 2000,
            fullResync: true,
            notes: [_remoteNote('a'), _remoteNote('b')],
          ),
        ),
      );
      expect(await h.notifier.triggerSync(), isTrue);
      expect(h.notifier.pendingFullResync, isNull);
      expect(
        (await NotesDao().getActive()).map((n) => n.id),
        unorderedEquals(['a', 'b']),
      );
      expect(await SyncMetaDao().getSyncCursor(), 2000);
    });

    test(
      'dirty presenti: il blocco precede markSynced, la dirty resta dirty',
      () async {
        final server = _Server();
        final h = await _seededCleanNotes(server, ['a', 'b', 'c', 'd']);
        addTearDown(h.container.dispose);
        final dao = NotesDao();
        await dao.upsert(_note('nuova', updatedAt: 1500));

        server.syncScript.add(
          _Reply(
            200,
            _syncBody(
              serverTime: 2000,
              fullResync: true,
              notes: [_remoteNote('a')],
            ),
          ),
        );
        expect(await h.notifier.triggerSync(), isFalse);
        expect((await dao.getActive()).length, 5);
        expect(
          (await dao.listDirty()).map((n) => n.id),
          contains('nuova'),
          reason: 'markSynced non deve partire prima della guardia',
        );
        expect(await SyncMetaDao().getSyncCursor(), 1000);
      },
    );

    test('allegati: chiave assente non tocca nulla, chiave vuota sopra '
        'soglia blocca', () async {
      final server = _Server();
      // La sync di login annuncia caps e restituisce un allegato pulito.
      server.syncScript.add(
        _Reply(
          200,
          _syncBody(
            caps: {'proto': 2, 'attachments': true},
            attachments: [_remoteAttachment('att1')],
          ),
        ),
      );
      final h = await _seededCleanNotes(server, ['a', 'b']);
      addTearDown(h.container.dispose);
      final attachmentsDao = AttachmentsDao();
      expect(await attachmentsDao.getById('att1'), isNotNull);

      // full_resync SENZA chiave attachments: allegati intoccati.
      server.syncScript.add(
        _Reply(
          200,
          _syncBody(
            serverTime: 2000,
            fullResync: true,
            notes: [_remoteNote('a'), _remoteNote('b')],
            caps: {'proto': 2, 'attachments': true},
          ),
        ),
      );
      expect(await h.notifier.triggerSync(), isTrue);
      expect(await attachmentsDao.getById('att1'), isNotNull);

      // full_resync con attachments vuoti: eliminerebbe 1 allegato su 1.
      Map<String, Object?> wipeAttachments() => _syncBody(
        serverTime: 3000,
        fullResync: true,
        notes: [_remoteNote('a'), _remoteNote('b')],
        attachments: const [],
        caps: {'proto': 2, 'attachments': true},
      );
      server.syncScript.add(_Reply(200, wipeAttachments()));
      expect(await h.notifier.triggerSync(), isFalse);
      expect(h.notifier.pendingFullResync!.attachmentsToDelete, 1);
      expect(await attachmentsDao.getById('att1'), isNotNull);
      expect(await SyncMetaDao().getSyncCursor(), 2000);

      server.syncScript.add(_Reply(200, wipeAttachments()));
      expect(await h.notifier.acceptPendingFullResync(), isTrue);
      expect(await attachmentsDao.getById('att1'), isNull);
    });

    test('P1-3: accettazione legata allo snapshot — modifica o nuova nota '
        'dopo il blocco ri-blocca invece di essere cancellata', () async {
      final server = _Server();
      final h = await _seededCleanNotes(server, ['a', 'b', 'c', 'd']);
      addTearDown(h.container.dispose);
      final dao = NotesDao();

      Map<String, Object?> anomalous() => _syncBody(
        serverTime: 2000,
        fullResync: true,
        notes: [_remoteNote('a')],
      );
      server.syncScript.add(_Reply(200, anomalous()));
      expect(await h.notifier.triggerSync(), isFalse);
      expect(h.notifier.pendingFullResync!.notesToDelete, 3);

      // L'utente continua a lavorare: modifica una nota destinata alla
      // cancellazione. L'accettazione data per la versione mostrata non
      // deve cancellare la nuova versione.
      await dao.upsert(
        _note('b', updatedAt: 2500).copyWith(content: 'modifica dopo blocco'),
      );
      server.syncScript.add(_Reply(200, anomalous()));
      expect(await h.notifier.acceptPendingFullResync(), isFalse);
      expect(h.notifier.pendingFullResync, isNotNull);
      expect(h.notifier.pendingFullResync!.notesToDelete, 3);
      expect((await dao.getById('b'))!.content, 'modifica dopo blocco');
      expect(await SyncMetaDao().getSyncCursor(), 1000);

      // E una nota creata dopo il blocco non era nei conteggi mostrati:
      // anche lei ri-blocca, con conteggi aggiornati.
      await dao.upsert(_note('e', updatedAt: 2600));
      server.syncScript.add(_Reply(200, anomalous()));
      expect(await h.notifier.acceptPendingFullResync(), isFalse);
      expect(h.notifier.pendingFullResync!.notesToDelete, 4);
      expect(h.notifier.pendingFullResync!.cleanNotes, 5);
      expect(await dao.getById('e'), isNotNull);

      // Accettando lo snapshot aggiornato, il giro applica.
      server.syncScript.add(_Reply(200, anomalous()));
      expect(await h.notifier.acceptPendingFullResync(), isTrue);
      expect((await dao.getActive()).map((n) => n.id), ['a']);
      expect(await SyncMetaDao().getSyncCursor(), 2000);
    });

    test('P2-1: full_resync di soli tombstone non aggira la guardia', () async {
      final server = _Server();
      final h = await _seededCleanNotes(server, ['a', 'b', 'c', 'd']);
      addTearDown(h.container.dispose);
      final dao = NotesDao();

      Map<String, Object?> allTombstones() => _syncBody(
        serverTime: 2000,
        fullResync: true,
        notes: [
          for (final id in ['a', 'b', 'c', 'd'])
            {..._remoteNote(id, updatedAt: 3000), 'deleted_at': 3000},
        ],
      );
      server.syncScript.add(_Reply(200, allTombstones()));
      expect(await h.notifier.triggerSync(), isFalse);
      expect(h.notifier.pendingFullResync!.notesToDelete, 4);
      expect(h.notifier.pendingFullResync!.cleanNotes, 4);
      expect((await dao.getActive()).length, 4);
      expect(await SyncMetaDao().getSyncCursor(), 1000);

      server.syncScript.add(_Reply(200, allTombstones()));
      expect(await h.notifier.acceptPendingFullResync(), isTrue);
      expect(await dao.getActive(), isEmpty);
    });

    test('P2-1: giri full_resync al 50% in sequenza: il cumulativo '
        'richiede conferma', () async {
      final server = _Server();
      final h = await _seededCleanNotes(server, ['a', 'b', 'c', 'd']);
      addTearDown(h.container.dispose);
      final dao = NotesDao();

      // Primo giro: elimina esattamente metà (2 su 4), sotto soglia.
      server.syncScript.add(
        _Reply(
          200,
          _syncBody(
            serverTime: 2000,
            fullResync: true,
            notes: [_remoteNote('a'), _remoteNote('b')],
          ),
        ),
      );
      expect(await h.notifier.triggerSync(), isTrue);
      expect((await dao.getActive()).length, 2);

      // Secondo giro: metà delle restanti (1 su 2), ma cumulativamente
      // 3 su 4 dall'inizio della finestra: deve bloccare.
      Map<String, Object?> second() => _syncBody(
        serverTime: 3000,
        fullResync: true,
        notes: [_remoteNote('a')],
      );
      server.syncScript.add(_Reply(200, second()));
      expect(await h.notifier.triggerSync(), isFalse);
      expect(h.notifier.pendingFullResync!.notesToDelete, 1);
      expect((await dao.getActive()).length, 2);
      expect(await SyncMetaDao().getSyncCursor(), 2000);

      server.syncScript.add(_Reply(200, second()));
      expect(await h.notifier.acceptPendingFullResync(), isTrue);
      expect((await dao.getActive()).map((n) => n.id), ['a']);
    });
  });

  group('DATA-02: copia di conflitto nel sync reale (P1-1)', () {
    test('dirty pushata e scartata in LWW: copia creata, visibile in '
        'stato delta e con avviso', () async {
      final server = _Server();
      final h = await _seededCleanNotes(server, ['a']);
      addTearDown(h.container.dispose);
      final dao = NotesDao();

      // Stato note caricato, così il refresh delta è quello osservato.
      final notesNotifier = h.container.read(notesProvider.notifier);
      for (
        var i = 0;
        i < 100 &&
            !(notesNotifier.initialLoadComplete &&
                notesNotifier.state.notes.any((n) => n.id == 'a'));
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(notesNotifier.state.notes.map((n) => n.id), contains('a'));

      // Modifica locale dirty; il server la scarta (remoto più recente)
      // e restituisce la versione remota nella stessa risposta.
      await dao.upsert(
        _note('a', updatedAt: 1500).copyWith(content: 'testo locale'),
      );
      server.syncScript.add(
        _Reply(
          200,
          _syncBody(
            serverTime: 2000,
            notes: [
              {..._remoteNote('a', updatedAt: 2000), 'content': 'remoto'},
            ],
          ),
        ),
      );
      expect(await h.notifier.triggerSync(), isTrue);

      expect((await dao.getById('a'))!.content, 'remoto');
      final active = await dao.getActive();
      expect(active, hasLength(2));
      final copy = active.singleWhere((n) => n.id != 'a');
      expect(copy.title, contains('(conflitto '));
      expect(copy.content, 'testo locale');
      expect(
        (await dao.listDirty()).map((n) => n.id),
        contains(copy.id),
        reason: 'la copia deve partire al prossimo push',
      );
      // Visibilità nel giro delta: in lista e con banner, senza refresh
      // completo.
      expect(notesNotifier.state.notes.map((n) => n.id), contains(copy.id));
      expect(notesNotifier.state.lastWriteError, contains('Conflitto'));
    });
  });

  group('DATA-01/UX-01: conferma prima del wipe cambio account', () {
    test('annullare conserva dati e non crea la nuova sessione; '
        'confermare azzera', () async {
      final server = _Server();
      final h = _Harness(server);
      addTearDown(h.container.dispose);
      expect(await h.login('A'), isTrue);

      await NotesDao().upsert(_note('nota-A', updatedAt: 1500));
      await FoldersDao().upsert(
        const FolderRow(
          id: 'cartella-A',
          name: 'Lavoro',
          parentId: null,
          isExpanded: true,
          updatedAt: 1500,
          deletedAt: null,
        ),
      );
      await h.notifier.logout();

      AccountSwitchWipeInfo? seen;
      final aborted = await h.login(
        'B',
        confirmAccountSwitch: (info) async {
          seen = info;
          return false;
        },
      );
      expect(aborted, isFalse);
      expect(seen, isNotNull);
      expect(seen!.notes, 1);
      expect(seen!.folders, 1);
      expect(seen!.unsynced, greaterThanOrEqualTo(1));
      expect(await NotesDao().getById('nota-A'), isNotNull);
      expect(await FoldersDao().getById('cartella-A'), isNotNull);
      expect(await h.storage.getSession(), isNull);
      expect(h.container.read(syncProvider).isAuthenticated, isFalse);
      expect(
        await SyncMetaDao().getAccountIdentity(),
        'http://localhost:8080|uid-A',
      );

      // Senza callback: fail-closed, nessun wipe silenzioso.
      expect(await h.login('B'), isFalse);
      expect(await NotesDao().getById('nota-A'), isNotNull);

      // Con conferma esplicita il cambio account procede.
      expect(
        await h.login('B', confirmAccountSwitch: (_) async => true),
        isTrue,
      );
      expect(await NotesDao().getById('nota-A'), isNull);
      expect(h.container.read(syncProvider).username, 'B');
    });

    test(
      'annullare da autenticati non è un logout: sessione precedente viva',
      () async {
        final server = _Server();
        final h = _Harness(server);
        addTearDown(h.container.dispose);
        expect(await h.login('A'), isTrue);
        await NotesDao().upsert(_note('nota-A', updatedAt: 1500));

        final aborted = await h.login(
          'B',
          confirmAccountSwitch: (_) async => false,
        );
        expect(aborted, isFalse);
        final state = h.container.read(syncProvider);
        expect(state.isAuthenticated, isTrue);
        expect(state.username, 'A');
        expect(state.serverUrl, 'http://localhost:8080');
        expect((await h.storage.getSession())!.token, 'token-A');
        expect(await NotesDao().getById('nota-A'), isNotNull);

        // La sessione A continua a sincronizzare.
        expect(await h.notifier.triggerSync(), isTrue);
      },
    );

    test(
      'legacy senza proprietario: conferma richiesta prima del wipe',
      () async {
        final server = _Server();
        final h = _Harness(server);
        addTearDown(h.container.dispose);
        await h.notifier.initialized;
        final db = await AppDatabase.instance.db;
        await db.delete(
          'sync_meta',
          where: 'key = ?',
          whereArgs: ['local_library_v1'],
        );
        await NotesDao().upsert(_note('nota-legacy'));
        await SyncMetaDao().setSyncCursor(500);

        expect(
          await h.login('nuovo', confirmAccountSwitch: (_) async => false),
          isFalse,
        );
        expect(await NotesDao().getById('nota-legacy'), isNotNull);

        expect(
          await h.login('nuovo', confirmAccountSwitch: (_) async => true),
          isTrue,
        );
        expect(await NotesDao().getById('nota-legacy'), isNull);
      },
    );

    test('stesso account: nessuna conferma richiesta', () async {
      final server = _Server();
      final h = _Harness(server);
      addTearDown(h.container.dispose);
      expect(await h.login('A'), isTrue);
      await NotesDao().upsert(_note('nota-A', updatedAt: 1500));
      await h.notifier.logout();

      var asked = false;
      expect(
        await h.login(
          'A',
          confirmAccountSwitch: (_) async {
            asked = true;
            return false;
          },
        ),
        isTrue,
      );
      expect(asked, isFalse);
      expect(await NotesDao().getById('nota-A'), isNotNull);
    });

    test('P2-8: soli tombstone dirty non sincronizzati: conferma '
        'richiesta comunque', () async {
      final server = _Server();
      final h = _Harness(server);
      addTearDown(h.container.dispose);
      expect(await h.login('A'), isTrue);
      final dao = NotesDao();
      await dao.upsert(_note('nota-A', updatedAt: 1500));
      expect(await h.notifier.triggerSync(), isTrue);
      // Cancellazione locale mai pushata: nessuna nota attiva, ma un
      // tombstone dirty che il wipe perderebbe in silenzio.
      await dao.upsert(
        _note('nota-A', updatedAt: 2000).copyWith(deletedAt: 2000),
      );
      await h.notifier.logout();

      // Senza callback: fail-closed anche con zero note attive.
      expect(await h.login('B'), isFalse);
      final tombstone = await dao.getById('nota-A');
      expect(tombstone, isNotNull);
      expect(tombstone!.isDeleted, isTrue);

      AccountSwitchWipeInfo? seen;
      expect(
        await h.login(
          'B',
          confirmAccountSwitch: (info) async {
            seen = info;
            return true;
          },
        ),
        isTrue,
      );
      expect(seen!.total, 0);
      expect(seen!.unsynced, greaterThanOrEqualTo(1));
      expect(await dao.getById('nota-A'), isNull);
    });
  });

  group('SEC-03: binding token↔server', () {
    test(
      'authorizedCall rifiuta una destinazione diversa dalla sessione',
      () async {
        final server = _Server();
        final h = _Harness(server);
        addTearDown(h.container.dispose);
        expect(await h.login('A'), isTrue);

        // Divergenza stato/storage: la sessione appartiene a un altro server.
        await h.storage.saveServerUrl('http://localhost:9999');
        var called = false;
        await expectLater(
          h.notifier.authorizedCall<int>((url, token) async {
            called = true;
            return 1;
          }),
          throwsA(
            isA<SyncApiException>().having((e) => e.statusCode, 'status', 401),
          ),
        );
        expect(called, isFalse, reason: 'nessuna richiesta deve partire');
      },
    );

    test('logout revoca sul server della sessione, non sullo stato', () async {
      final server = _Server();
      final h = _Harness(server);
      addTearDown(h.container.dispose);
      expect(await h.login('A'), isTrue);
      await h.storage.saveServerUrl('http://localhost:9999');

      await h.notifier.logout();
      expect(server.logoutUris.single.port, 9999);
    });

    test('login fallito non sovrascrive serverUrl/isAuthenticated né '
        'cancella la sessione precedente', () async {
      final server = _Server()..failLoginFor = 'B';
      final h = _Harness(server);
      addTearDown(h.container.dispose);
      expect(await h.login('A'), isTrue);

      expect(await h.login('B'), isFalse);
      final state = h.container.read(syncProvider);
      expect(state.isAuthenticated, isTrue);
      expect(state.username, 'A');
      expect(state.serverUrl, 'http://localhost:8080');
      expect((await h.storage.getSession())!.token, 'token-A');
    });
  });

  group('SEC-04: identità del refresh', () {
    test('refresh con altro user_id: rifiutato, nulla salvato', () async {
      final server = _Server()..refreshUserId = 'uid-B';
      final h = _Harness(server);
      addTearDown(h.container.dispose);
      expect(await h.login('A'), isTrue);

      server.syncScript.add(_Reply(401, {'error': 'token scaduto'}));
      expect(await h.notifier.triggerSync(), isFalse);
      expect(server.refreshCalls, 1);
      expect(
        await h.storage.getSession(),
        isNull,
        reason: 'i token dell\'altro account non vanno salvati',
      );
      expect(h.container.read(syncProvider).isAuthenticated, isFalse);
    });

    test('refresh con stessa identità: sync riprovata e riuscita', () async {
      final server = _Server();
      final h = _Harness(server);
      addTearDown(h.container.dispose);
      expect(await h.login('A'), isTrue);

      server.syncScript.add(_Reply(401, {'error': 'token scaduto'}));
      server.syncScript.add(_Reply(200, _syncBody(serverTime: 2000)));
      expect(await h.notifier.triggerSync(), isTrue);
      expect((await h.storage.getSession())!.token, 'token-rinnovato');
      expect((await h.storage.getSession())!.userId, 'uid-A');
    });
  });

  group('SEC-05: plausibilità server_time', () {
    test('regressione e futuro assurdo rifiutati, skew moderato ok', () async {
      final server = _Server();
      final h = await _seededCleanNotes(server, ['a']);
      addTearDown(h.container.dispose);
      final dao = NotesDao();

      server.syncScript.add(
        _Reply(200, _syncBody(serverTime: 500, notes: [_remoteNote('x')])),
      );
      expect(await h.notifier.triggerSync(), isFalse);
      expect(await dao.getById('x'), isNull, reason: 'nulla applicato');
      expect(await SyncMetaDao().getSyncCursor(), 1000);

      final farFuture =
          DateTime.now().millisecondsSinceEpoch + 30 * 24 * 60 * 60 * 1000;
      server.syncScript.add(
        _Reply(
          200,
          _syncBody(serverTime: farFuture, notes: [_remoteNote('y')]),
        ),
      );
      expect(await h.notifier.triggerSync(), isFalse);
      expect(await dao.getById('y'), isNull);
      expect(await SyncMetaDao().getSyncCursor(), 1000);
      expect(
        h.container.read(syncProvider).lastSyncMessage,
        contains('futuro'),
      );

      // Skew moderato (1 ora avanti): server legittimo, si accetta.
      final skewed = DateTime.now().millisecondsSinceEpoch + 60 * 60 * 1000;
      server.syncScript.add(_Reply(200, _syncBody(serverTime: skewed)));
      expect(await h.notifier.triggerSync(), isTrue);
      expect(await SyncMetaDao().getSyncCursor(), skewed);
    });
  });

  test('UX-05: login riuscito ma sync iniziale fallita è visibile', () async {
    final server = _Server();
    server.syncScript.add(_Reply(500, {'error': 'boom'}));
    final h = _Harness(server);
    addTearDown(h.container.dispose);

    expect(await h.login('A'), isTrue, reason: 'autenticazione riuscita');
    final state = h.container.read(syncProvider);
    expect(state.isAuthenticated, isTrue);
    expect(
      state.lastSyncMessageKind,
      SyncMessageKind.error,
      reason: 'la UI non deve annunciare una sync riuscita',
    );
  });
}
