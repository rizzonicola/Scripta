// Benchmark diagnostico (nessuna asserzione di soglia): primo giro, giro
// no-op e giro con UNA nota modificata (mediana di 3) su librerie di 1.000
// e 10.000 note, server finto in memoria senza latenza (tempi ottimistici:
// su rete vera dominano le richieste). Fuori dalla suite ordinaria, come
// reading_parse_benchmark_test.dart:
//   flutter test --dart-define=RUN_BENCHMARKS=true \
//     test/webdav_note_hash_benchmark_test.dart
// ignore_for_file: avoid_print
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/services/secure_storage_service.dart'
    show StoredWebDavCredentials;
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/sync/webdav/webdav_client.dart';
import 'package:scripta/features/sync/webdav/webdav_runner.dart';

import 'support/fake_webdav_server.dart';

const _baseSegments = ['remote.php', 'dav', 'files', 'user', 'Scripta'];
const _baseUrl = 'https://cloud.example.com/remote.php/dav/files/user/Scripta';
const _credentials = StoredWebDavCredentials(
  url: _baseUrl,
  username: 'user',
  appPassword: 'app-password',
  folder: 'Scripta',
);

String _uuid(int n) =>
    '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';

/// Contenuto Markdown realistico (~1,5 KB), diverso per nota.
String _content(int i) {
  final buffer = StringBuffer('# Nota $i\n\n');
  for (var s = 0; s < 9; s++) {
    buffer.writeln(
      'Paragrafo $s della nota $i con **grassetto**, *corsivo* e un '
      '[link](https://example.com/$i/$s): testo abbastanza lungo da '
      'rappresentare una nota vera, non una riga vuota.\n',
    );
  }
  return buffer.toString();
}

NoteRow _note(int i, {String? content, int updatedAt = 2000}) => NoteRow(
  id: _uuid(i),
  title: 'Nota $i',
  content: content ?? _content(i),
  folderId: null,
  isFavorite: false,
  isPinned: false,
  orderIndex: 0,
  createdAt: 1000,
  updatedAt: updatedAt,
  deletedAt: null,
);

void main() {
  const runBenchmarks = bool.fromEnvironment('RUN_BENCHMARKS');
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'giro WebDAV con una modifica: 1.000 e 10.000 note',
    () async {
      AppDatabase.ensureFactoryInitialized();
      for (final count in [1000, 10000]) {
        final tmp = await Directory.systemTemp.createTemp('scripta_bench_');
        final server = FakeWebDavServer(
          quotaUsedBytes: 100,
          quotaAvailableBytes: 100000000,
        );
        server.seedCollection(_baseSegments);
        var now = 100000;
        AppDatabase.debugDatabasePathOverride = p.join(tmp.path, 'bench.db');

        Future<WebDavRoundResult> sync() async {
          now += 1000;
          final client = WebDavClient(
            baseUrl: _baseUrl,
            username: 'user',
            password: 'app-password',
            httpClient: server.client,
          );
          try {
            return await WebDavSyncRunner(
              client: client,
              credentials: _credentials,
              attachmentStore: AttachmentStore(
                rootProvider: () async => Directory(p.join(tmp.path, 'store')),
              ),
              hooks: WebDavRoundHooks(
                confirmMassDeletion: (_) async => true,
                syncOrdering: false,
                deviceId: _uuid(999999),
                nowMillis: () => now,
              ),
            ).run();
          } finally {
            client.close();
          }
        }

        // Semina in blocco (non misurata) e primo giro (upload completo).
        final dao = NotesDao();
        for (var start = 1; start <= count; start += 500) {
          await dao.upsertBatch([
            for (var i = start; i < start + 500 && i <= count; i++) _note(i),
          ]);
        }
        final firstWatch = Stopwatch()..start();
        final first = await sync();
        firstWatch.stop();
        expect(first.noOp, isFalse);
        expect(first.uploaded, count);

        // Giro no-op (riferimento) e tre giri con una modifica: mediana.
        final noopWatch = Stopwatch()..start();
        final noop = await sync();
        noopWatch.stop();
        expect(noop.noOp, isTrue);

        final times = <int>[];
        for (var round = 0; round < 3; round++) {
          await dao.upsert(
            _note(
              1,
              content: '${_content(1)}\nModifica giro $round.\n',
              updatedAt: 3000 + round,
            ),
          );
          final watch = Stopwatch()..start();
          final result = await sync();
          watch.stop();
          expect(result.noOp, isFalse);
          expect(result.uploaded, 1);
          times.add(watch.elapsedMilliseconds);
        }
        times.sort();
        print(
          'webdav.round notes=$count first=${firstWatch.elapsedMilliseconds}ms '
          'noop=${noopWatch.elapsedMilliseconds}ms '
          'one-change median=${times[1]}ms runs=$times',
        );

        await AppDatabase.instance.close();
        AppDatabase.debugDatabasePathOverride = null;
        await tmp.delete(recursive: true);
      }
    },
    skip: runBenchmarks ? false : 'benchmark: RUN_BENCHMARKS=true',
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
