import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/core/database/folders_dao.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/services/secure_storage_service.dart'
    show StoredWebDavCredentials;
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/sync/models/sync_models.dart';
import 'package:scripta/features/sync/webdav/webdav_attachment_adapter.dart';
import 'package:scripta/features/sync/webdav/webdav_client.dart';
import 'package:scripta/features/sync/webdav/webdav_errors.dart';
import 'package:scripta/features/sync/webdav/webdav_mapping.dart';
import 'package:scripta/features/sync/webdav/webdav_merge.dart';
import 'package:scripta/features/sync/webdav/webdav_runner.dart';

import 'support/fake_webdav_server.dart';

const baseSegments = ['remote.php', 'dav', 'files', 'user', 'Scripta'];
const baseUrl = 'https://cloud.example.com/remote.php/dav/files/user/Scripta';
const credentials = StoredWebDavCredentials(
  url: baseUrl,
  username: 'user',
  appPassword: 'app-password',
  folder: 'Scripta',
);

String uuid(int n) =>
    '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';

NoteRow note(
  int id, {
  String content = 'contenuto',
  int updatedAt = 2000,
  int? deletedAt,
}) => NoteRow(
  id: uuid(id),
  title: 'Nota $id',
  content: content,
  folderId: null,
  isFavorite: false,
  isPinned: false,
  orderIndex: 0,
  createdAt: 1000,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
);

/// Client che ritarda le richieste scelte e misura la concorrenza
/// massima per metodo: prova che il parallelismo è reale e ≤ 3.
class _TrackingClient extends http.BaseClient {
  _TrackingClient(this._inner);

  final http.Client _inner;
  Duration Function(http.BaseRequest request)? delayFor;
  final Map<String, int> _inFlight = {};
  final Map<String, int> maxInFlight = {};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final key = request.method;
    final now = (_inFlight[key] ?? 0) + 1;
    _inFlight[key] = now;
    if (now > (maxInFlight[key] ?? 0)) maxInFlight[key] = now;
    try {
      final delay = delayFor?.call(request) ?? Duration.zero;
      if (delay > Duration.zero) await Future<void>.delayed(delay);
      return await _inner.send(request);
    } finally {
      _inFlight[key] = (_inFlight[key] ?? 1) - 1;
    }
  }
}

class _Device {
  _Device(this.name, this.root);

  final String name;
  final Directory root;
  int now = 100000;
  int exportOrderingCalls = 0;

  String get dbPath => p.join(root.path, '$name.db');
  AttachmentStore get store => AttachmentStore(
    rootProvider: () async => Directory(p.join(root.path, '$name-store')),
  );

  Future<T> on<T>(Future<T> Function() body) async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = dbPath;
    return body();
  }

  Future<WebDavRoundResult> sync(
    FakeWebDavServer server, {
    _TrackingClient? tracking,
    bool syncOrdering = true,
    bool Function()? isCurrent,
  }) {
    return on(() async {
      now += 1000;
      final client = WebDavClient(
        baseUrl: baseUrl,
        username: 'user',
        password: 'app-password',
        httpClient: tracking ?? server.client,
      );
      try {
        final runner = WebDavSyncRunner(
          client: client,
          credentials: credentials,
          attachmentStore: store,
          hooks: WebDavRoundHooks(
            confirmMassDeletion: (_) async => true,
            exportOrdering: () async {
              exportOrderingCalls++;
              return {
                'folders': <String, int>{},
                'sort_modes': <String, String>{},
                'folder_orders': <String, List<String>>{},
              };
            },
            applyOrdering: (_) async => false,
            syncOrdering: syncOrdering,
            deviceId: uuid(900),
            nowMillis: () => now,
            isCurrent: isCurrent,
          ),
        );
        return await runner.run();
      } finally {
        client.close();
      }
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late _Device a;
  late _Device b;
  late FakeWebDavServer server;

  setUp(() async {
    AppDatabase.ensureFactoryInitialized();
    tmp = await Directory.systemTemp.createTemp('scripta_webdav_perf_');
    a = _Device('a', tmp);
    b = _Device('b', tmp);
    server = FakeWebDavServer(
      quotaUsedBytes: 100,
      quotaAvailableBytes: 1000000,
    );
    server.seedCollection(baseSegments);
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<void> seedNotes(_Device device, int count, {int start = 1}) {
    return device.on(() async {
      for (var i = start; i < start + count; i++) {
        await NotesDao().upsert(note(i, content: 'contenuto $i'));
      }
    });
  }

  test('download note paralleli max 3, contenuti completi', () async {
    await seedNotes(a, 9);
    await a.sync(server);
    final tracking = _TrackingClient(server.client)
      ..delayFor = (r) => r.method == 'GET' && r.url.path.contains('/notes/')
          ? const Duration(milliseconds: 30)
          : Duration.zero;
    final result = await b.sync(server, tracking: tracking);
    expect(result.downloaded, 9);
    expect(tracking.maxInFlight['GET'], 3);
    await b.on(() async {
      final notes = await NotesDao().getActive();
      expect(notes, hasLength(9));
      expect(notes.map((n) => n.content).toSet(), {
        for (var i = 1; i <= 9; i++) 'contenuto $i',
      });
      expect(await NotesDao().dirtyIds(), isEmpty);
    });
  });

  test('download: primo errore in ordine di piano, niente applicato', () async {
    await seedNotes(a, 6);
    await a.sync(server);
    // Id 1 fallisce 429 ma risponde per ultimo; id 2 fallisce 500
    // subito. L'errore riportato deve essere quello di piano (429).
    server.intercept = (request) {
      if (request.method != 'GET') return null;
      if (request.url.path.contains('${uuid(1)}.md')) {
        return http.Response('', 429, headers: {'retry-after': '1'});
      }
      if (request.url.path.contains('${uuid(2)}.md')) {
        return http.Response('', 500);
      }
      return null;
    };
    final tracking = _TrackingClient(server.client)
      ..delayFor = (r) => r.url.path.contains('${uuid(1)}.md')
          ? const Duration(milliseconds: 80)
          : const Duration(milliseconds: 10);
    await expectLater(
      b.sync(server, tracking: tracking),
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.rateLimited,
        ),
      ),
    );
    await b.on(() async {
      expect(await NotesDao().getActive(), isEmpty);
    });
  });

  test('verifica esterna note parallela max 3, un GET per nota', () async {
    await seedNotes(a, 6);
    await a.sync(server);
    await b.sync(server);
    // Edit esterni: fingerprint diversi dal base, verifica richiesta.
    for (var i = 1; i <= 6; i++) {
      server.seedFile([
        ...baseSegments,
        'notes',
        '${uuid(i)}.md',
      ], utf8.encode('esterno $i'));
    }
    server.requests.clear();
    final tracking = _TrackingClient(server.client)
      ..delayFor = (r) => r.method == 'GET' && r.url.path.contains('/notes/')
          ? const Duration(milliseconds: 30)
          : Duration.zero;
    final result = await b.sync(server, tracking: tracking);
    expect(tracking.maxInFlight['GET'], 3);
    final noteGets = server.requests
        .where((r) => r.method == 'GET' && r.path.contains('/notes/'))
        .length;
    expect(noteGets, 6);
    expect(result.downloaded, 6);
    await b.on(() async {
      final notes = await NotesDao().getActive();
      expect(notes.map((n) => n.content).toSet(), {
        for (var i = 1; i <= 6; i++) 'esterno $i',
      });
    });
  });

  test('DELETE post-manifest paralleli max 3', () async {
    await seedNotes(a, 12);
    await a.sync(server);
    await b.sync(server);
    await a.on(() async {
      for (var i = 1; i <= 6; i++) {
        await NotesDao().upsert(
          note(i, content: 'contenuto $i', updatedAt: 5000, deletedAt: 5000),
        );
      }
    });
    final tracking = _TrackingClient(server.client)
      ..delayFor = (r) => r.method == 'DELETE'
          ? const Duration(milliseconds: 30)
          : Duration.zero;
    await a.sync(server, tracking: tracking);
    expect(tracking.maxInFlight['DELETE'], 3);
    for (var i = 1; i <= 6; i++) {
      expect(
        server.exists([...baseSegments, 'notes', '${uuid(i)}.md']),
        isFalse,
      );
    }
    for (var i = 7; i <= 12; i++) {
      expect(
        server.exists([...baseSegments, 'notes', '${uuid(i)}.md']),
        isTrue,
      );
    }
  });

  test(
    'DELETE: fallimento parziale contato, altre cancellazioni fatte',
    () async {
      await seedNotes(a, 12);
      await a.sync(server);
      await b.sync(server);
      await a.on(() async {
        for (var i = 1; i <= 6; i++) {
          await NotesDao().upsert(
            note(i, content: 'contenuto $i', updatedAt: 5000, deletedAt: 5000),
          );
        }
      });
      server.intercept = (request) {
        if (request.method == 'DELETE' &&
            request.url.path.contains('${uuid(3)}.md')) {
          return http.Response('', 500);
        }
        return null;
      };
      final result = await a.sync(server);
      expect(result.orphanFilesReported, greaterThanOrEqualTo(0));
      expect(
        result.warnings.where((w) => w.value == 1),
        isNotEmpty,
        reason: 'un fallimento DELETE contato come orfano',
      );
      expect(
        server.exists([...baseSegments, 'notes', '${uuid(3)}.md']),
        isTrue,
      );
      for (final i in [1, 2, 4, 5, 6]) {
        expect(
          server.exists([...baseSegments, 'notes', '${uuid(i)}.md']),
          isFalse,
        );
      }
      // Manifest comunque scritto con i tombstone.
      expect(server.exists([...baseSegments, 'manifest.json']), isTrue);
    },
  );

  test('fingerprint pochi path: stat mirato, niente secondo listing', () async {
    await seedNotes(a, 1);
    server.requests.clear();
    await a.sync(server);
    final notesListings = server.requests.where(
      (r) =>
          r.method == 'PROPFIND' &&
          r.headers['depth'] == '1' &&
          r.path.endsWith('/notes/'),
    );
    // Solo il listing iniziale: il fingerprint post-upload è uno
    // stat Depth 0 sul singolo path.
    expect(notesListings, hasLength(1));
    final stats = server.requests.where(
      (r) =>
          r.method == 'PROPFIND' &&
          r.headers['depth'] == '0' &&
          r.path.contains('${uuid(1)}.md'),
    );
    expect(stats.length, greaterThanOrEqualTo(2)); // guardia + fingerprint
    // E il giro dopo è no-op: fingerprint corretto.
    final noop = await a.sync(server);
    expect(noop.noOp, isTrue);
  });

  test('fingerprint molti path: listing intero resta', () async {
    await seedNotes(a, 6);
    server.requests.clear();
    await a.sync(server);
    final notesListings = server.requests.where(
      (r) =>
          r.method == 'PROPFIND' &&
          r.headers['depth'] == '1' &&
          r.path.endsWith('/notes/'),
    );
    expect(notesListings, hasLength(2)); // iniziale + fingerprint
    final noop = await a.sync(server);
    expect(noop.noOp, isTrue);
  });

  test('ordering disabilitato: exportOrdering mai chiamato', () async {
    await seedNotes(a, 1);
    await a.sync(server, syncOrdering: false);
    expect(a.exportOrderingCalls, 0);
    await a.sync(server, syncOrdering: true);
    expect(a.exportOrderingCalls, greaterThan(0));
  });

  test(
    'switch durante download paralleli: cancellato, niente applicato',
    () async {
      await seedNotes(a, 6);
      await a.sync(server);
      var current = true;
      final tracking = _TrackingClient(server.client)
        ..delayFor = (r) {
          if (r.method == 'GET' && r.url.path.contains('/notes/')) {
            // Lo switch avviene mentre i download sono in volo.
            Future<void>.delayed(const Duration(milliseconds: 5), () {
              current = false;
            });
            return const Duration(milliseconds: 40);
          }
          return Duration.zero;
        };
      await expectLater(
        b.sync(server, tracking: tracking, isCurrent: () => current),
        throwsA(isA<WebDavRoundCancelled>()),
      );
      await b.on(() async {
        expect(await NotesDao().getActive(), isEmpty);
      });
    },
  );

  group('unit micro', () {
    test('encode cache: stesso piano riusa i byte, parametri diversi no', () {
      final cache = ResultingManifestEncodeCache();
      final snapshot = WebDavManifestSnapshot(
        generation: 2,
        generatedAt: 123456,
        notes: [
          WebDavRemoteNote(
            dto: NoteChangeDto(
              id: uuid(1),
              title: 'N',
              content: '',
              folderId: null,
              isFavorite: false,
              isPinned: false,
              orderIndex: 0,
              createdAt: 1000,
              updatedAt: 2000,
              deletedAt: null,
            ),
            contentUpdatedAt: 2000,
            sha256: 'a' * 64,
            sizeBytes: 3,
          ),
        ],
      );
      final first = cache.encode(
        snapshot,
        vaultId: uuid(99),
        prevHash: 'b' * 64,
        minGeneration: 0,
        nowMillis: 999,
      );
      final second = cache.encode(
        snapshot,
        vaultId: uuid(99),
        prevHash: 'b' * 64,
        minGeneration: 0,
        nowMillis: 555555,
      );
      expect(identical(first.bytes, second.bytes), isTrue);
      expect(second.generation, 2);
      final otherPrev = cache.encode(
        snapshot,
        vaultId: uuid(99),
        prevHash: 'c' * 64,
        minGeneration: 0,
        nowMillis: 999,
      );
      expect(identical(first.bytes, otherPrev.bytes), isFalse);
      // generatedAt 0: non deterministico, mai riuso.
      const zeroSnapshot = WebDavManifestSnapshot(generation: 1);
      final z1 = cache.encode(
        zeroSnapshot,
        vaultId: uuid(99),
        prevHash: null,
        minGeneration: 0,
        nowMillis: 1000,
      );
      final z2 = cache.encode(
        zeroSnapshot,
        vaultId: uuid(99),
        prevHash: null,
        minGeneration: 0,
        nowMillis: 2000,
      );
      expect(identical(z1.bytes, z2.bytes), isFalse);
      expect(z1.bytes, isNot(z2.bytes));
    });

    test('discendenti precalcolati: equivalenza e riuso liste', () {
      final folders = [
        FolderRow(
          id: uuid(1),
          name: 'root-tomb',
          parentId: null,
          isExpanded: true,
          updatedAt: 2000,
          deletedAt: 3000,
        ),
        FolderRow(
          id: uuid(2),
          name: 'child',
          parentId: uuid(1),
          isExpanded: true,
          updatedAt: 2000,
          deletedAt: 3000,
        ),
        FolderRow(
          id: uuid(3),
          name: 'grandchild',
          parentId: uuid(2),
          isExpanded: true,
          updatedAt: 2000,
          deletedAt: null,
        ),
      ];
      final notesInFolders = [
        NoteRow(
          id: uuid(4),
          title: 'n4',
          content: 'x',
          folderId: uuid(3),
          isFavorite: false,
          isPinned: false,
          orderIndex: 0,
          createdAt: 1000,
          updatedAt: 2000,
          deletedAt: null,
        ),
        NoteRow(
          id: uuid(5),
          title: 'n5',
          content: 'y',
          folderId: uuid(2),
          isFavorite: false,
          isPinned: false,
          orderIndex: 0,
          createdAt: 1000,
          updatedAt: 2000,
          deletedAt: null,
        ),
      ];
      final descendants = tombstoneDescendants(
        folders: folders,
        notes: notesInFolders,
        attachments: const [],
      );
      // Semantica completa: root vede anche il nipote e la sua nota.
      expect(descendants[uuid(1)]!.folders, [uuid(2), uuid(3)]);
      expect(descendants[uuid(1)]!.notes, [uuid(4), uuid(5)]);
      final withCache = localMergeInput(
        folders: folders,
        notes: notesInFolders,
        attachments: const [],
        dirtyFolderIds: const {},
        dirtyNoteIds: const {},
        dirtyAttachmentIds: const {},
        hasLocalBlob: (_) => false,
        base: const WebDavBaseState(),
        precomputedDescendants: descendants,
      );
      final withoutCache = localMergeInput(
        folders: folders,
        notes: notesInFolders,
        attachments: const [],
        dirtyFolderIds: const {},
        dirtyNoteIds: const {},
        dirtyAttachmentIds: const {},
        hasLocalBlob: (_) => false,
        base: const WebDavBaseState(),
      );
      for (var i = 0; i < folders.length; i++) {
        expect(
          withCache.folders[i].descendantFolderIds,
          withoutCache.folders[i].descendantFolderIds,
        );
        expect(
          withCache.folders[i].descendantNoteIds,
          withoutCache.folders[i].descendantNoteIds,
        );
      }
      // Riuso effettivo: la lista è quella della cache del giro.
      expect(
        identical(
          withCache.folders[0].descendantFolderIds,
          descendants[uuid(1)]!.folders,
        ),
        isTrue,
      );
    });

    test(
      'hasLocalBlob length-only: symlink e dimensione sbagliata falsi',
      () async {
        final store = AttachmentStore(
          rootProvider: () async => Directory(p.join(tmp.path, 'store')),
        );
        final client = WebDavClient(
          baseUrl: baseUrl,
          username: 'user',
          password: 'app-password',
          httpClient: server.client,
        );
        addTearDown(client.close);
        final adapter = WebDavAttachmentAdapter(client: client, store: store);
        final sha = 'a' * 64;
        AttachmentRow row(int size) => AttachmentRow(
          id: uuid(7),
          name: 'doc.pdf',
          folderId: null,
          kind: 'pdf',
          mime: 'application/pdf',
          sizeBytes: size,
          sha256: sha,
          isFavorite: false,
          isPinned: false,
          createdAt: 1000,
          updatedAt: 2000,
          deletedAt: null,
          uploadState: 1,
        );
        expect(await adapter.hasLocalBlob(row(4)), isFalse);
        final file = await store.fileFor(sha);
        await file.parent.create(recursive: true);
        await file.writeAsBytes([1, 2, 3, 4]);
        expect(await adapter.hasLocalBlob(row(4)), isTrue);
        expect(await adapter.hasLocalBlob(row(5)), isFalse);
        // Symlink con dimensione giusta: mai presente (ATT-07).
        await file.delete();
        final target = File(p.join(tmp.path, 'target.bin'));
        await target.writeAsBytes([1, 2, 3, 4]);
        await Link(file.path).create(target.path);
        expect(await adapter.hasLocalBlob(row(4)), isFalse);
      },
    );
  });
}
