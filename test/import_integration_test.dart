import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:saf/saf.dart';
import 'package:scripta/core/database/folders_dao.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/features/export/services/export_archive.dart';
import 'package:scripta/features/import/services/import_parser.dart';
import 'package:scripta/features/import/services/import_service.dart';
import 'package:scripta/features/folders/providers/folder_provider.dart';
import 'package:scripta/features/notes/providers/notes_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Integrazione: esportazione → archivio (o cartella su disco) → importazione,
// con i veri `FolderNotifier` / `NotesNotifier` e DAO IN MEMORIA al posto di
// SQLite. Si verifica ciò che l'utente vede dopo l'importazione:
//  * le note che l'esportazione mette in `Non_Catalogate/` stanno alla radice
//    ("Tutte le note"), e nessuna cartella con quel nome compare in sidebar;
//  * il titolo di ogni nota è quello originale, prefisso numerico compreso.
//
// Le asserzioni leggono le righe che i notifier hanno scritto nei DAO: è ciò
// che SQLite conserverebbe, e la fonte di verità dell'app (UI reattiva al DB).

// ---------------------------------------------------------------------------
// DAO in memoria
// ---------------------------------------------------------------------------

class _MemoryNotesDao implements NotesDao {
  final Map<String, NoteRow> rows = {};

  @override
  Future<List<NoteRow>> getActive() async =>
      rows.values.where((r) => !r.isDeleted).toList();

  @override
  Future<List<NoteRow>> getByIds(Iterable<String> ids) async => [
    for (final id in ids)
      if (rows[id] != null) rows[id]!,
  ];

  @override
  Future<void> upsert(NoteRow row) async => rows[row.id] = row;

  @override
  Future<void> upsertBatch(List<NoteRow> list) async {
    for (final r in list) {
      rows[r.id] = r;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class _MemoryFoldersDao implements FoldersDao {
  final Map<String, FolderRow> rows = {};

  @override
  Future<List<FolderRow>> getActive() async =>
      rows.values.where((r) => !r.isDeleted).toList();

  @override
  Future<void> upsert(FolderRow row) async => rows[row.id] = row;

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

/// SAF finto: riproduce `walk` e `readFileStream` senza canali nativi. I URI
/// sono costruiti come li restituirebbe il provider Android; le letture sono
/// contate per verificare che un file oltre il limite venga rifiutato prima
/// di leggerne i byte.
class _FakeSafPlatform extends SafPlatform {
  static const root = SafDocumentFile(
    uri: 'content://tree/root',
    name: 'Backup',
    isDir: true,
    length: 0,
    lastModified: 0,
  );

  final List<SafWalkEntry> _entries = [];
  final Map<String, Uint8List> _contents = {};
  int reads = 0;
  int? lastBufferSize;
  bool closed = false;

  void addDirectory(String path) {
    _entries.add(
      SafWalkEntry(
        file: SafDocumentFile(
          uri: '${root.uri}/$path',
          name: path.split('/').last,
          isDir: true,
          length: 0,
          lastModified: 0,
        ),
        relativePath: path,
      ),
    );
  }

  void addFile(String path, String text, {int? declaredLength}) {
    addBytes(
      path,
      Uint8List.fromList(utf8.encode(text)),
      declaredLength: declaredLength,
    );
  }

  void addBytes(String path, Uint8List data, {int? declaredLength}) {
    final uri = '${root.uri}/$path';
    _contents[uri] = data;
    _entries.add(
      SafWalkEntry(
        file: SafDocumentFile(
          uri: uri,
          name: path.split('/').last,
          isDir: false,
          length: declaredLength ?? data.length,
          lastModified: 0,
        ),
        relativePath: path,
      ),
    );
  }

  @override
  Stream<SafWalkEntry> walk(String dirUri) =>
      Stream<SafWalkEntry>.fromIterable(_entries);

  @override
  Future<Stream<Uint8List>> readFileStream(
    String uri, {
    int? start,
    int bufferSize = 4194304,
  }) async {
    reads++;
    lastBufferSize = bufferSize;
    final data = _contents[uri];
    if (data == null) throw StateError('file inatteso: $uri');
    return _chunks(data, start ?? 0, bufferSize);
  }

  Stream<Uint8List> _chunks(Uint8List data, int from, int size) async* {
    try {
      var offset = from;
      while (offset < data.length) {
        final end = offset + size > data.length ? data.length : offset + size;
        yield Uint8List.sublistView(data, offset, end);
        offset = end;
      }
    } finally {
      closed = true;
    }
  }
}

/// `FolderNotifier` vuole un `Ref`: lo si ottiene da un provider banale.
final Provider<Ref> _refProvider = Provider<Ref>((ref) => ref);

/// Lascia che le operazioni asincrone in coda (caricamento iniziale dei
/// notifier, scritture "fire and forget" nei DAO) si concludano, senza
/// ritardi fissi: ogni giro cede il controllo all'event loop.
Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

// ---------------------------------------------------------------------------
// Dati di esempio: un backup completo con tutti i casi che contano
// ---------------------------------------------------------------------------

final List<ExportFolder> _folders = [
  (id: 'f-lavoro', name: 'Lavoro', parentId: null),
  (id: 'f-prog', name: '2 - Progetti', parentId: 'f-lavoro'),
  (id: 'f-pers', name: 'Personale', parentId: null),
];

ExportNote _n(
  String id,
  String title,
  String content,
  String? folderId, {
  bool isFavorite = false,
  bool isPinned = false,
  int orderIndex = 0,
  int createdAtMs = 1000,
  int updatedAtMs = 2000,
}) => (
  id: id,
  title: title,
  content: content,
  folderId: folderId,
  isFavorite: isFavorite,
  isPinned: isPinned,
  orderIndex: orderIndex,
  createdAtMs: createdAtMs,
  updatedAtMs: updatedAtMs,
);

final List<ExportNote> _notes = [
  // Senza cartella e con cartella sconosciuta: finiscono in Non_Catalogate/.
  _n('11111111-0000', '1 - Nome Nota', 'corpo A', null),
  _n('22222222-0000', '10 cose da fare', 'corpo B', 'cartella-fantasma'),
  // Il testo inizia con un proprio "# Nome Nota": l'esportazione non antepone
  // il titolo, che sopravvive solo nel nome del file ("1 - Nome Nota.md").
  _n('33333333-0000', '1 - Nome Nota', '# Nome Nota\n\ncorpo C', 'f-lavoro'),
  // Stesso titolo nella stessa cartella: "Riunione.md" e "Riunione (2).md".
  _n('44444444-0000', 'Riunione', 'uno', 'f-lavoro'),
  _n('55555555-0000', 'Riunione', 'due', 'f-lavoro'),
  _n('66666666-0000', '01. Introduzione', 'intro', 'f-prog'),
  _n('77777777-0000', '2024-01-05 Diario', '# Oggi\n\nsole', 'f-pers'),
  // Caratteri illegali nei nomi di file: il titolo vero sta nell'intestazione.
  _n('88888888-0000', 'Capitolo 1/2: "Intro"', 'x', 'f-pers'),
];

/// "cartella|titolo|testo" di ciò che l'utente deve ritrovarsi dopo l'import.
const List<String> _expectedImported = [
  'radice|1 - Nome Nota|corpo A',
  'radice|10 cose da fare|corpo B',
  'Lavoro|1 - Nome Nota|# Nome Nota\n\ncorpo C',
  'Lavoro|Riunione|uno',
  'Lavoro|Riunione|due',
  'Lavoro/2 - Progetti|01. Introduzione|intro',
  'Personale|2024-01-05 Diario|# Oggi\n\nsole',
  'Personale|Capitolo 1/2: "Intro"|x',
];

const int _expectedFolderCount = 3;

ZipResult _exportBackup() =>
    buildNotesZip((folders: _folders, notes: _notes, settings: null));

List<String> _zipNames(Uint8List bytes) => [
  for (final f in ZipDecoder().decodeBytes(bytes).files)
    if (f.isFile) f.name,
];

/// ZIP "fatto da altri strumenti": nomi e contenuti a piacere.
Uint8List _zipOf(Map<String, String> files) {
  final archive = Archive();
  files.forEach((name, text) {
    final bytes = utf8.encode(text);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  });
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// Forma confrontabile (e ordinata) delle voci estratte.
List<String> _describe(List<ImportEntry> entries) => [
  for (final e in entries)
    '${e.folderPathSegments.join('/')}|${e.fileName}|${e.rawContent}',
]..sort();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late _MemoryNotesDao notesDao;
  late _MemoryFoldersDao foldersDao;
  late FolderNotifier folders;
  late NotesNotifier notes;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    notesDao = _MemoryNotesDao();
    foldersDao = _MemoryFoldersDao();
    container = ProviderContainer();
    folders = FolderNotifier(
      container.read(_refProvider),
      foldersDao: foldersDao,
      notesDao: notesDao,
    );
    notes = NotesNotifier(dao: notesDao);
    // Il caricamento iniziale (DAO vuoti) sostituisce lo stato: va concluso
    // PRIMA di importare, altrimenti potrebbe sovrascrivere le note appena
    // inserite. Nell'app l'import è sempre molto successivo all'avvio.
    await _settle();
  });

  tearDown(() async {
    await _settle();
    notes.dispose();
    folders.dispose();
    container.dispose();
  });

  /// Percorso "A/B/C" della cartella [id], oppure `null` per la radice.
  String? pathOf(String? id) {
    if (id == null) return null;
    final names = <String>[];
    String? current = id;
    while (current != null) {
      final row = foldersDao.rows[current]!;
      names.add(row.name);
      current = row.parentId;
    }
    return names.reversed.join('/');
  }

  List<String> folderPaths() => [
    for (final id in foldersDao.rows.keys) pathOf(id)!,
  ];

  List<String> importedSummary() => [
    for (final n in notesDao.rows.values)
      '${pathOf(n.folderId) ?? 'radice'}|${n.title}|${n.content}',
  ];

  Future<({int importedNotes, int importedFolders})> commit(
    List<ImportEntry> entries,
  ) async {
    final result = await ImportService.commitEntries(folders, notes, entries);
    await _settle();
    return result;
  }

  group('ZIP prodotto dall\'esportazione', () {
    test(
      'il backup contiene davvero il contenitore Non_Catalogate (premessa del difetto)',
      () {
        final names = _zipNames(_exportBackup().bytes);

        expect(
          names.where((n) => n.startsWith('$uncatalogedFolderName/')),
          unorderedEquals([
            '$uncatalogedFolderName/1 - Nome Nota.md',
            '$uncatalogedFolderName/10 cose da fare.md',
          ]),
        );
      },
    );

    test(
      'esporta → importa: struttura della radice e titoli identici',
      () async {
        final result = await commit(
          ImportService.decodeZipEntries(_exportBackup().bytes),
        );

        expect(result.importedNotes, _notes.length);
        expect(result.importedFolders, _expectedFolderCount);
        expect(
          folderPaths(),
          unorderedEquals(['Lavoro', 'Lavoro/2 - Progetti', 'Personale']),
        );
        expect(importedSummary(), unorderedEquals(_expectedImported));
      },
    );

    test(
      'difetto 1: le note senza cartella stanno alla radice, senza cartella "Non_Catalogate"',
      () async {
        await commit(ImportService.decodeZipEntries(_exportBackup().bytes));

        expect(
          foldersDao.rows.values.where((f) => isUncatalogedFolderName(f.name)),
          isEmpty,
          reason: 'nessuna cartella visibile con il nome del contenitore',
        );
        final uncategorized = notesDao.rows.values
            .where(
              (n) =>
                  n.title == '10 cose da fare' ||
                  (n.title == '1 - Nome Nota' && n.content == 'corpo A'),
            )
            .toList();
        expect(uncategorized, hasLength(2));
        for (final note in uncategorized) {
          expect(
            note.folderId,
            isNull,
            reason: '"${note.title}" deve comparire solo in "Tutte le note"',
          );
        }
      },
    );

    test(
      'difetto 2: "1 - Nome Nota" conserva il prefisso anche se il testo inizia con "# Nome Nota"',
      () async {
        await commit(ImportService.decodeZipEntries(_exportBackup().bytes));

        final imported = notesDao.rows.values.singleWhere(
          (n) => n.content.startsWith('# Nome Nota'),
        );
        expect(imported.title, '1 - Nome Nota');
        expect(imported.content, '# Nome Nota\n\ncorpo C');
      },
    );

    test(
      'il manifest ripristina metadati, contenuto esatto e cartelle vuote',
      () async {
        final zip = buildNotesZip((
          folders: [
            (id: 'f', name: 'Lavoro', parentId: null),
            (id: 'vuota', name: 'Vuota', parentId: 'f'),
          ],
          notes: [
            _n(
              'nota-1',
              '1 - Titolo originale',
              '# Intestazione diversa\n\ncorpo esatto',
              'f',
              isFavorite: true,
              isPinned: true,
              orderIndex: 42,
              createdAtMs: 1000,
              updatedAtMs: 2000,
            ),
          ],
          settings: const {'theme': 'dark', 'font_size': 18},
        ));
        final bundle = ImportService.decodeZipBundle(zip.bytes);

        expect(bundle.entries.single.manifestNote, isNotNull);
        expect(
          bundle.emptyFolderPaths,
          containsAll(<String>['Lavoro', 'Lavoro/Vuota']),
        );
        expect(bundle.settings, const {'theme': 'dark', 'font_size': 18});

        final result = await ImportService.commitEntries(
          folders,
          notes,
          bundle.entries,
          emptyFolderPaths: bundle.emptyFolderPaths,
        );
        await _settle();

        expect(result.importedFolders, 2);
        expect(folderPaths(), unorderedEquals(['Lavoro', 'Lavoro/Vuota']));
        final imported = notesDao.rows.values.single;
        expect(imported.title, '1 - Titolo originale');
        expect(imported.content, '# Intestazione diversa\n\ncorpo esatto');
        expect(imported.isFavorite, isTrue);
        expect(imported.isPinned, isTrue);
        expect(imported.orderIndex, 42);
        expect(imported.createdAt, 1000);
        expect(imported.updatedAt, 2000);
      },
    );

    test(
      'importare due volte è additivo: note raddoppiate, cartelle riusate, ancora nessuna Non_Catalogate',
      () async {
        final bytes = _exportBackup().bytes;
        await commit(ImportService.decodeZipEntries(bytes));
        final second = await commit(ImportService.decodeZipEntries(bytes));

        expect(second.importedNotes, _notes.length);
        expect(
          second.importedFolders,
          0,
          reason: 'le cartelle esistenti si riusano',
        );
        expect(notesDao.rows, hasLength(_notes.length * 2));
        expect(foldersDao.rows, hasLength(_expectedFolderCount));
        expect(
          importedSummary(),
          unorderedEquals([..._expectedImported, ..._expectedImported]),
        );
      },
    );

    test(
      'una cartella "Non_Catalogate" creata da vecchie importazioni non riceve nuove note',
      () async {
        final legacy = folders.addFolder(uncatalogedFolderName);
        await _settle();

        final result = await commit(
          ImportService.decodeZipEntries(_exportBackup().bytes),
        );

        expect(
          result.importedFolders,
          _expectedFolderCount,
          reason: 'quella vecchia non conta né si riusa',
        );
        expect(
          notesDao.rows.values.where((n) => n.folderId == legacy.id),
          isEmpty,
        );
        expect(
          foldersDao.rows.values.where((f) => isUncatalogedFolderName(f.name)),
          hasLength(1),
          reason: 'solo quella già presente: l\'import non ne crea altre',
        );
      },
    );

    test(
      'una cartella vera annidata "Lavoro/Non_Catalogate" resta una cartella',
      () async {
        final bytes = _zipOf({
          'Lavoro/Non_Catalogate/x.md': 'dentro',
          'Non_Catalogate/y.md': 'radice',
        });

        final result = await commit(ImportService.decodeZipEntries(bytes));

        expect(result.importedFolders, 2);
        expect(
          folderPaths(),
          unorderedEquals(['Lavoro', 'Lavoro/Non_Catalogate']),
        );
        expect(
          importedSummary(),
          unorderedEquals([
            'Lavoro/Non_Catalogate|x|dentro',
            'radice|y|radice',
          ]),
        );
      },
    );

    test('un archivio senza note non crea nulla', () async {
      final result = await commit(ImportService.decodeZipEntries(_zipOf({})));

      expect(result.importedNotes, 0);
      expect(result.importedFolders, 0);
      expect(notesDao.rows, isEmpty);
      expect(foldersDao.rows, isEmpty);
    });
  });

  group('ZIP creati da altri strumenti', () {
    test('separatori Windows, rumore di macOS e file non-nota', () async {
      final bytes = _zipOf({
        r'Lavoro\Sub\n.md': '# n\n\ncorpo',
        r'Non_Catalogate\A.md': 'a',
        'Reale/ok.md': 'ok',
        '__MACOSX/Lavoro/._n.md': 'spazzatura',
        'Lavoro/._n.md': 'spazzatura',
        'Lavoro/immagine.png': 'png',
        'Lavoro/.DS_Store': 'bin',
      });

      final result = await commit(ImportService.decodeZipEntries(bytes));

      expect(result.importedNotes, 3);
      expect(
        folderPaths(),
        unorderedEquals(['Lavoro', 'Lavoro/Sub', 'Reale']),
        reason: 'né "Non_Catalogate" né "__MACOSX" diventano cartelle',
      );
      expect(
        importedSummary(),
        unorderedEquals(['Lavoro/Sub|n|corpo', 'radice|A|a', 'Reale|ok|ok']),
      );
    });

    test('un file sopra il limite di una nota viene rifiutato', () {
      const size = ImportService.maxEntryBytes + 1;
      final archive = Archive()
        ..addFile(ArchiveFile('Grande.md', size, Uint8List(size)));
      final bytes = Uint8List.fromList(ZipEncoder().encode(archive));

      expect(
        () => ImportService.decodeZipEntries(bytes),
        throwsFormatException,
      );
    });

    test('il manifest non può contenere una nota oltre il limite', () {
      final manifest = jsonEncode({
        'format': 'scripta-backup',
        'version': 1,
        'folders': <Object>[],
        'notes': [
          {
            'path': 'Grande.md',
            'id': 'n1',
            'title': 'Grande',
            'content': 'x' * (ImportService.maxEntryBytes + 1),
            'folderId': null,
            'isFavorite': false,
            'isPinned': false,
            'orderIndex': 0,
            'createdAt': null,
            'updatedAt': null,
          },
        ],
      });
      final bytes = _zipOf({
        'scripta-backup.json': manifest,
        'Grande.md': 'corpo piccolo',
      });

      expect(
        () => ImportService.decodeZipEntries(bytes),
        throwsFormatException,
      );
    });

    test('troppi file da importare vengono rifiutati', () {
      final archive = Archive();
      for (var i = 0; i <= ImportService.maxImportedFiles; i++) {
        archive.addFile(ArchiveFile('n$i.md', 1, const [97]));
      }
      final bytes = Uint8List.fromList(ZipEncoder().encode(archive));

      expect(
        () => ImportService.decodeZipEntries(bytes),
        throwsFormatException,
      );
    });

    test('un percorso troppo profondo viene rifiutato', () {
      final deepName = [
        for (var i = 0; i <= ImportService.maxFolderDepth; i++) 'd$i',
        'nota.md',
      ].join('/');
      final bytes = _zipOf({deepName: 'contenuto'});

      expect(
        () => ImportService.decodeZipEntries(bytes),
        throwsFormatException,
      );
    });
  });

  group('cartella scelta sul filesystem', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('scripta_import_');
    });

    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    Future<void> write(List<String> segments, String text) async {
      final file = File(p.joinAll([root.path, ...segments]));
      await file.parent.create(recursive: true);
      await file.writeAsString(text);
    }

    test(
      'stesse regole dello ZIP: radice, annidamento, rumore di macOS',
      () async {
        await write(['Non_Catalogate', '1 - Nome Nota.md'], 'radice');
        await write([
          'Lavoro',
          '2 - Progetti',
          '01. Introduzione.md',
        ], '# Introduzione\n\ncorpo');
        await write(['Lavoro', 'Non_Catalogate', 'x.md'], 'vera cartella');
        await write(['superiore.md'], 'in cima');
        await write(['__MACOSX', 'Lavoro', '._x.md'], 'spazzatura');
        await write(['Lavoro', '._x.md'], 'spazzatura');
        await write(['Lavoro', '.DS_Store'], 'bin');
        await write(['Lavoro', 'immagine.png'], 'png');

        final entries = await ImportService.extractFromDirectory(root);
        final result = await commit(entries);

        expect(result.importedNotes, 4);
        expect(
          folderPaths(),
          unorderedEquals([
            'Lavoro',
            'Lavoro/2 - Progetti',
            'Lavoro/Non_Catalogate',
          ]),
        );
        expect(
          importedSummary(),
          unorderedEquals([
            'radice|1 - Nome Nota|radice',
            // "# Introduzione" non è l'eco di "01. Introduzione": il titolo con
            // il prefisso numerico vince e l'intestazione resta nel testo.
            'Lavoro/2 - Progetti|01. Introduzione|# Introduzione\n\ncorpo',
            'Lavoro/Non_Catalogate|x|vera cartella',
            'radice|superiore|in cima',
          ]),
        );
      },
    );

    test(
      'importare la cartella equivale a importare lo ZIP da cui proviene',
      () async {
        final zipBytes = _exportBackup().bytes;
        for (final file in ZipDecoder().decodeBytes(zipBytes).files) {
          if (!file.isFile) continue;
          final target = File(p.joinAll([root.path, ...file.name.split('/')]));
          await target.parent.create(recursive: true);
          await target.writeAsBytes(file.content as List<int>);
        }

        final fromDisk = await ImportService.extractFromDirectory(root);
        final fromZip = ImportService.decodeZipEntries(zipBytes);
        expect(_describe(fromDisk), _describe(fromZip));

        final result = await commit(fromDisk);
        expect(result.importedFolders, _expectedFolderCount);
        expect(importedSummary(), unorderedEquals(_expectedImported));
      },
    );

    test(
      'un "\\" nel nome di un file è un carattere, non un separatore (Linux, macOS, Android, iOS)',
      () async {
        await write(['Lavoro', r'a\b.md'], 'x');

        final entries = await ImportService.extractFromDirectory(root);

        expect(entries, hasLength(1));
        expect(entries.single.folderPathSegments, ['Lavoro']);
        expect(entries.single.fileName, r'a\b.md');
      },
      skip: Platform.isWindows
          ? 'su Windows il backslash non è ammesso in un nome di file'
          : null,
    );

    test('una cartella vuota non produce nulla', () async {
      final entries = await ImportService.extractFromDirectory(root);
      final result = await commit(entries);

      expect(entries, isEmpty);
      expect(result.importedNotes, 0);
      expect(result.importedFolders, 0);
    });

    test(
      'le voci ignorate contano nel limite globale della directory',
      () async {
        await write(['immagine-1.png'], 'x');
        await write(['immagine-2.png'], 'x');
        await write(['immagine-3.png'], 'x');

        await expectLater(
          ImportService.extractFromDirectoryWithLimit(
            root,
            maxVisitedEntries: 2,
          ),
          throwsFormatException,
        );
      },
    );

    test(
      'un file oltre il limite viene rifiutato dopo la lettura limitata',
      () async {
        final file = File(p.join(root.path, 'Grande.md'));
        final raf = await file.open(mode: FileMode.write);
        await raf.truncate(ImportService.maxEntryBytes + 1);
        await raf.close();

        await expectLater(
          ImportService.extractFromDirectory(root),
          throwsFormatException,
        );
      },
    );

    test(
      'readLimitedBytes accetta uno stream entro il limite esatto',
      () async {
        final bytes = await ImportService.readLimitedBytes(
          Stream<List<int>>.fromIterable([
            [1, 2],
            [3, 4, 5],
          ]),
          5,
        );

        expect(bytes, orderedEquals([1, 2, 3, 4, 5]));
      },
    );

    test(
      'readLimitedBytes interrompe lo stream ZIP al limite più un byte',
      () async {
        var yielded = 0;
        Stream<List<int>> chunks() async* {
          for (var i = 0; i < 100; i++) {
            yielded++;
            yield Uint8List.fromList(
              List<int>.generate(64, (index) => i * 64 + index),
            );
          }
        }

        final bytes = await ImportService.readLimitedBytes(chunks(), 100);

        expect(bytes, hasLength(101));
        expect(bytes, orderedEquals(List<int>.generate(101, (i) => i)));
        expect(yielded, 2, reason: 'il resto dello stream non viene consumato');
      },
    );
  });

  group('cartella scelta con SAF (Android)', () {
    late SafPlatform original;

    setUp(() {
      original = SafPlatform.instance;
    });

    tearDown(() {
      SafPlatform.instance = original;
    });

    Future<List<ImportEntry>> extract(_FakeSafPlatform platform) {
      SafPlatform.instance = platform;
      return ImportService.extractFromSafDirectory(
        Saf(),
        _FakeSafPlatform.root,
      );
    }

    test(
      'stesse regole dello ZIP: radice, annidamento, rumore di macOS',
      () async {
        final platform = _FakeSafPlatform()
          ..addDirectory('Lavoro')
          ..addFile('Non_Catalogate/1 - Nome Nota.md', 'radice')
          ..addFile(
            'Lavoro/2 - Progetti/01. Introduzione.md',
            '# Introduzione\n\ncorpo',
          )
          ..addFile('Lavoro/Non_Catalogate/x.md', 'vera cartella')
          ..addFile('superiore.md', 'in cima')
          ..addFile('__MACOSX/Lavoro/._x.md', 'spazzatura')
          ..addFile('Lavoro/._x.md', 'spazzatura')
          ..addFile('Lavoro/immagine.png', 'png');

        final entries = await extract(platform);
        final result = await commit(entries);

        expect(result.importedNotes, 4);
        expect(
          folderPaths(),
          unorderedEquals([
            'Lavoro',
            'Lavoro/2 - Progetti',
            'Lavoro/Non_Catalogate',
          ]),
        );
        expect(
          importedSummary(),
          unorderedEquals([
            'radice|1 - Nome Nota|radice',
            'Lavoro/2 - Progetti|01. Introduzione|# Introduzione\n\ncorpo',
            'Lavoro/Non_Catalogate|x|vera cartella',
            'radice|superiore|in cima',
          ]),
        );
      },
    );

    test(
      'un file sopra il limite viene rifiutato senza essere letto',
      () async {
        final platform = _FakeSafPlatform()
          ..addFile(
            'Grande.md',
            'x',
            declaredLength: ImportService.maxEntryBytes + 1,
          );

        await expectLater(extract(platform), throwsFormatException);
        expect(platform.reads, 0);
      },
    );

    test(
      'la dimensione effettiva viene ricontrollata dopo la lettura',
      () async {
        final platform = _FakeSafPlatform()
          ..addBytes(
            'Grande.md',
            Uint8List(ImportService.maxEntryBytes + 1),
            declaredLength: 1,
          );

        await expectLater(extract(platform), throwsFormatException);
        // La lettura si ferma al limite e chiude lo stream, senza leggere
        // tutto il contenuto della dimensione dichiarata.
        expect(platform.reads, 1);
        expect(platform.lastBufferSize, ImportService.safReadChunkBytes);
        expect(platform.closed, isTrue);
      },
    );

    test(
      'una dimensione dichiarata corretta richiede una sola lettura',
      () async {
        final platform = _FakeSafPlatform()..addFile('nota.md', 'contenuto');

        final entries = await extract(platform);

        expect(entries.single.rawContent, 'contenuto');
        expect(platform.reads, 1);
        expect(platform.closed, isTrue);
      },
    );

    test(
      'se il provider dichiara meno byte del reale, la nota resta intera',
      () async {
        final platform = _FakeSafPlatform()
          ..addFile('nota.md', 'contenuto', declaredLength: 1);

        final entries = await extract(platform);

        expect(entries.single.rawContent, 'contenuto');
        expect(platform.reads, 1);
        expect(platform.closed, isTrue);
      },
    );

    test('una cartella con troppe voci viene rifiutata', () async {
      final platform = _FakeSafPlatform();
      for (var i = 0; i <= ImportService.maxZipEntries; i++) {
        platform.addDirectory('dir$i');
      }

      await expectLater(extract(platform), throwsFormatException);
      expect(platform.reads, 0);
    });

    test(
      'percorsi fuori dalla radice e file non-nota vengono ignorati',
      () async {
        final platform = _FakeSafPlatform()
          ..addFile('../fuori.md', 'x')
          ..addFile('Lavoro/../../fuori.md', 'x')
          ..addFile('/assoluto.md', 'x')
          ..addFile('Lavoro/immagine.png', 'png')
          ..addFile('Lavoro/nota.md', 'dentro');

        final entries = await extract(platform);

        expect(entries, hasLength(1));
        expect(entries.single.folderPathSegments, ['Lavoro']);
        expect(entries.single.fileName, 'nota.md');
        expect(entries.single.rawContent, 'dentro');
        expect(platform.reads, 1);
      },
    );
  });
}
