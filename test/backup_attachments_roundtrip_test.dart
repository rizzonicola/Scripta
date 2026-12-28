import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/database/folders_dao.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/services/backup_manifest.dart';
import 'package:scripta/features/export/services/export_archive.dart';
import 'package:scripta/features/folders/providers/folder_provider.dart';
import 'package:scripta/features/import/services/import_parser.dart';
import 'package:scripta/features/import/services/import_service.dart';
import 'package:scripta/features/notes/providers/notes_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Bonifica 2026-12-28: DATA-05/UX-02 (allegati nel backup), DATA-06
// (limiti simmetrici), DATA-08 (commit: cartelle attese prima delle note,
// esiti per elemento), DATA-09 (Markdown modificato vince, note solo nel
// manifest recuperate, scarti dichiarati), DATA-10 (cartelle omonime e
// Non_Catalogate vera), DATA-13 (dedup reimport), DATA-23 (nomi Windows,
// non-UTF8 dichiarato).

class _MemoryNotesDao implements NotesDao {
  final Map<String, NoteRow> rows = {};
  final List<String> log;
  _MemoryNotesDao(this.log);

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
    log.add('notes');
    for (final r in list) {
      rows[r.id] = r;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class _MemoryFoldersDao implements FoldersDao {
  final Map<String, FolderRow> rows = {};
  final List<String> log;
  _MemoryFoldersDao(this.log);

  @override
  Future<List<FolderRow>> getActive() async =>
      rows.values.where((r) => !r.isDeleted).toList();

  @override
  Future<void> upsert(FolderRow row) async {
    // Scrittura lenta: se il commit non attendesse la coda cartelle, le
    // note verrebbero inserite prima che questa riga esista (DATA-08).
    await Future<void>.delayed(const Duration(milliseconds: 5));
    log.add('folder:${row.name}');
    rows[row.id] = row;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

final Provider<Ref> _refProvider = Provider<Ref>((ref) => ref);

Future<void> _settle() async {
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

ExportNote _note(String id, String title, String content, {String? folderId}) =>
    (
      id: id,
      title: title,
      content: content,
      folderId: folderId,
      isFavorite: false,
      isPinned: false,
      orderIndex: 0,
      createdAtMs: 1000,
      updatedAtMs: 2000,
    );

final Uint8List _pdfBytes = Uint8List.fromList(
  utf8.encode('%PDF-1.4 contenuto finto del pdf'),
);
final String _pdfSha = sha256.convert(_pdfBytes).toString();

// Contenuto distinto da _pdfBytes: un allegato solo-metadati con lo stesso
// hash di un blob presente verrebbe (correttamente) ripristinato da quel
// blob deduplicato, quindi non risulterebbe affatto "senza file".
final Uint8List _remotePdfBytes = Uint8List.fromList(
  utf8.encode('%PDF-1.4 altro contenuto, mai scaricato'),
);
final String _remotePdfSha = sha256.convert(_remotePdfBytes).toString();

ExportAttachment _attachment(
  String id,
  String name, {
  String? folderId,
  Uint8List? bytes,
  int uploadState = 1,
  String? sha256Override,
  int? sizeBytesOverride,
}) => (
  id: id,
  name: name,
  folderId: folderId,
  kind: 'pdf',
  mime: 'application/pdf',
  sizeBytes: sizeBytesOverride ?? _pdfBytes.length,
  sha256: sha256Override ?? _pdfSha,
  isFavorite: true,
  isPinned: false,
  createdAtMs: 3000,
  updatedAtMs: 4000,
  uploadState: uploadState,
  bytes: bytes,
);

Uint8List _zipOf(Map<String, List<int>> files) {
  final archive = Archive();
  files.forEach((name, bytes) {
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  });
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

List<String> _zipNames(Uint8List bytes) => [
  for (final f in ZipDecoder().decodeBytes(bytes).files)
    if (f.isFile) f.name,
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late _MemoryNotesDao notesDao;
  late _MemoryFoldersDao foldersDao;
  late FolderNotifier folders;
  late NotesNotifier notes;
  late List<String> writeLog;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    writeLog = [];
    notesDao = _MemoryNotesDao(writeLog);
    foldersDao = _MemoryFoldersDao(writeLog);
    container = ProviderContainer();
    folders = FolderNotifier(
      container.read(_refProvider),
      foldersDao: foldersDao,
      notesDao: notesDao,
    );
    notes = NotesNotifier(dao: notesDao);
    await _settle();
  });

  tearDown(() async {
    await _settle();
    notes.dispose();
    folders.dispose();
    container.dispose();
  });

  group('DATA-05: allegati nel backup', () {
    test('round-trip export→import con allegati, dedupe per hash', () async {
      final zip = buildNotesZipWithAttachments((
        request: (
          folders: [(id: 'f1', name: 'Lavoro', parentId: null)],
          notes: [_note('n1', 'Nota', 'corpo', folderId: 'f1')],
          settings: null,
        ),
        attachments: [
          _attachment('a1', 'documento.pdf', folderId: 'f1', bytes: _pdfBytes),
          // Stesso contenuto, altro nome: un solo blob nello ZIP.
          _attachment('a2', 'copia.pdf', folderId: 'f1', bytes: _pdfBytes),
          // Solo metadati (mai scaricato, contenuto diverso dai blob
          // presenti): niente blob, contato a parte.
          _attachment(
            'a3',
            'remoto.pdf',
            uploadState: 0,
            sha256Override: _remotePdfSha,
            sizeBytesOverride: _remotePdfBytes.length,
          ),
        ],
      ));

      expect(zip.noteCount, 1);
      expect(zip.attachmentCount, 3);
      expect(zip.blobCount, 1);
      expect(zip.missingBlobCount, 1);
      expect(_zipNames(zip.bytes), contains('attachments/$_pdfSha'));
      expect(
        _zipNames(zip.bytes).where((n) => n.startsWith('attachments/')),
        hasLength(1),
      );

      final bundle = ImportService.decodeZipBundle(zip.bytes);
      expect(bundle.attachments, hasLength(3));
      final withBytes = bundle.attachments.where((a) => a.bytes != null);
      expect(withBytes, hasLength(2));
      expect(withBytes.first.bytes, _pdfBytes);
      expect(withBytes.first.meta.isFavorite, isTrue);
      expect(bundle.warnings, isEmpty);

      final imported = <(String, String?)>[];
      final result = await ImportService.commitEntries(
        folders,
        notes,
        bundle.entries,
        manifestFolders: bundle.manifestFolders,
        attachments: bundle.attachments,
        attachmentSink: (attachment, folderId) async {
          imported.add((attachment.meta.name, folderId));
          return AttachmentImportOutcome.imported;
        },
      );
      await _settle();
      expect(result.importedNotes, 1);
      expect(result.importedAttachments, 3);
      expect(result.skippedAttachments, 0);
      // Gli allegati in cartella ricevono l'id reale della cartella creata.
      final lavoroId = foldersDao.rows.values.single.id;
      expect(imported.where((e) => e.$2 == lavoroId), hasLength(2));
      expect(imported.where((e) => e.$2 == null), hasLength(1));
    });

    test('backup vecchio senza allegati resta importabile', () {
      final zip = buildNotesZip((
        folders: const [],
        notes: [_note('n1', 'Nota', 'corpo')],
        settings: null,
      ));
      final bundle = ImportService.decodeZipBundle(zip.bytes);
      expect(bundle.entries, hasLength(1));
      expect(bundle.attachments, isEmpty);
      expect(bundle.warnings, isEmpty);
    });

    test('backup nuovo: manifest resta v1 e leggibile senza la sezione '
        'allegati (compatibilità con versioni vecchie)', () {
      final zip = buildNotesZipWithAttachments((
        request: (
          folders: const [],
          notes: [_note('n1', 'Nota', 'corpo')],
          settings: null,
        ),
        attachments: [_attachment('a1', 'doc.pdf', bytes: _pdfBytes)],
      ));
      final archive = ZipDecoder().decodeBytes(zip.bytes);
      final manifestFile = archive.files.singleWhere(
        (f) => f.name == backupManifestFileName,
      );
      final json = jsonDecode(
        utf8.decode(manifestFile.content as List<int>),
      ) as Map<String, dynamic>;
      expect(json['version'], 1);
      expect(json.containsKey('attachments'), isTrue);
      // Una versione vecchia ignora la chiave sconosciuta e le voci blob
      // (non Markdown): simulato rimuovendo la sezione e decodificando.
      final withoutAttachments = Map<String, dynamic>.from(json)
        ..remove('attachments');
      final decoded = BackupManifest.fromJson(withoutAttachments);
      expect(decoded.notes, hasLength(1));
      expect(decoded.attachments, isEmpty);
      // Le voci note restano quelle attese: il blob non è una nota.
      expect(ImportService.decodeZipEntries(zip.bytes).map((e) => e.fileName), [
        'Nota.md',
      ]);
    });

    test('voci allegato malformate nel manifest: scartate e dichiarate, '
        'le note si importano comunque', () {
      final manifest = jsonEncode({
        'format': 'scripta-backup',
        'version': 1,
        'folders': [],
        'notes': [
          {
            'path': 'Non_Catalogate/Nota.md',
            'id': 'n1',
            'title': 'Nota',
            'content': 'corpo',
            'folderId': null,
          },
        ],
        'attachments': [
          // Hash non valido.
          {
            'id': 'x1',
            'name': 'a.pdf',
            'kind': 'pdf',
            'mime': 'application/pdf',
            'sizeBytes': 10,
            'sha256': 'non-un-hash',
            'blobPath': null,
          },
          // blobPath arbitrario (path traversal travestito).
          {
            'id': 'x2',
            'name': 'b.pdf',
            'kind': 'pdf',
            'mime': 'application/pdf',
            'sizeBytes': 10,
            'sha256': _pdfSha,
            'blobPath': '../../etc/passwd',
          },
          // kind/mime incoerenti.
          {
            'id': 'x3',
            'name': 'c.pdf',
            'kind': 'pdf',
            'mime': 'image/png',
            'sizeBytes': 10,
            'sha256': _pdfSha,
            'blobPath': null,
          },
          // Dimensione oltre il tetto.
          {
            'id': 'x4',
            'name': 'd.pdf',
            'kind': 'pdf',
            'mime': 'application/pdf',
            'sizeBytes': BackupManifest.maxAttachmentBytes + 1,
            'sha256': _pdfSha,
            'blobPath': null,
          },
        ],
      });
      final zip = _zipOf({
        backupManifestFileName: utf8.encode(manifest),
        'Non_Catalogate/Nota.md': utf8.encode('# Nota\n\ncorpo'),
      });
      final bundle = ImportService.decodeZipBundle(zip);
      expect(bundle.entries, hasLength(1));
      expect(bundle.attachments, isEmpty);
      expect(bundle.warnings.join(), contains('4 allegati'));
    });

    test('blob mancante o di dimensione sbagliata: dichiarato', () {
      BackupManifest manifestWith(String? blobPath, int size) => BackupManifest(
        folders: const [],
        notes: const [],
        attachments: [
          BackupAttachment(
            id: 'a1',
            name: 'doc.pdf',
            folderId: null,
            kind: 'pdf',
            mime: 'application/pdf',
            sizeBytes: size,
            sha256: _pdfSha,
            isFavorite: false,
            isPinned: false,
            createdAt: null,
            updatedAt: null,
            uploadState: 1,
            blobPath: blobPath,
          ),
        ],
      );

      final missing = ImportService.decodeZipBundle(
        _zipOf({
          backupManifestFileName: utf8.encode(
            manifestWith(
              backupAttachmentBlobPath(_pdfSha),
              _pdfBytes.length,
            ).encode(),
          ),
        }),
      );
      expect(missing.attachments.single.bytes, isNull);
      expect(missing.warnings.join(), contains('mancava nello ZIP'));

      final corrupt = ImportService.decodeZipBundle(
        _zipOf({
          backupManifestFileName: utf8.encode(
            manifestWith(
              backupAttachmentBlobPath(_pdfSha),
              _pdfBytes.length + 5,
            ).encode(),
          ),
          'attachments/$_pdfSha': _pdfBytes,
        }),
      );
      expect(corrupt.attachments.single.bytes, isNull);
      expect(corrupt.warnings.join(), contains('dimensione diversa'));
    });

    test('P1-2: stesso contenuto e stesso nome in cartelle diverse: '
        'entrambi ripristinati', () async {
      final zip = buildNotesZipWithAttachments((
        request: (
          folders: [
            (id: 'f1', name: 'Uno', parentId: null),
            (id: 'f2', name: 'Due', parentId: null),
          ],
          notes: const [],
          settings: null,
        ),
        attachments: [
          _attachment('a1', 'doc.pdf', folderId: 'f1', bytes: _pdfBytes),
          _attachment('a2', 'doc.pdf', folderId: 'f2', bytes: _pdfBytes),
        ],
      ));
      final bundle = ImportService.decodeZipBundle(zip.bytes);
      expect(bundle.attachments.where((a) => a.bytes != null), hasLength(2));
      expect(bundle.warnings, isEmpty);

      final importedFolders = <String?>[];
      final result = await ImportService.commitEntries(
        folders,
        notes,
        bundle.entries,
        manifestFolders: bundle.manifestFolders,
        attachments: bundle.attachments,
        attachmentSink: (attachment, folderId) async {
          importedFolders.add(folderId);
          return AttachmentImportOutcome.imported;
        },
      );
      await _settle();
      expect(result.importedAttachments, 2);
      expect(result.skippedAttachments, 0);
      expect(importedFolders.toSet(), hasLength(2));
    });

    test('P2-5: export con byte corrotti a parità di dimensione: blob '
        'escluso e contato come corrotto, non come incluso', () {
      final corrupted = Uint8List.fromList(_pdfBytes)..[10] ^= 0xff;
      final zip = buildNotesZipWithAttachments((
        request: (folders: const [], notes: const [], settings: null),
        attachments: [_attachment('a1', 'doc.pdf', bytes: corrupted)],
      ));
      expect(zip.blobCount, 0);
      expect(zip.missingBlobCount, 0);
      expect(zip.corruptBlobCount, 1);
      expect(_zipNames(zip.bytes), isNot(contains('attachments/$_pdfSha')));

      final bundle = ImportService.decodeZipBundle(zip.bytes);
      expect(bundle.attachments.single.bytes, isNull);
      expect(bundle.attachments.single.meta.blobPath, isNull);
    });

    test('P2-4: esito solo-metadati non verificato contato e dichiarato '
        'nel riepilogo', () async {
      final meta = BackupAttachment(
        id: 'a1',
        name: 'remoto.pdf',
        folderId: null,
        kind: 'pdf',
        mime: 'application/pdf',
        sizeBytes: _pdfBytes.length,
        sha256: _pdfSha,
        isFavorite: false,
        isPinned: false,
        createdAt: null,
        updatedAt: null,
        uploadState: 0,
        blobPath: null,
      );
      final result = await ImportService.commitEntries(
        folders,
        notes,
        const [],
        attachments: [ImportAttachment(meta: meta)],
        attachmentSink: (attachment, folderId) async =>
            AttachmentImportOutcome.importedUnverified,
      );
      expect(result.importedAttachments, 1);
      expect(result.skippedAttachments, 0);
      expect(result.warnings.join(), contains('non verificati'));
    });

    test('uploadState fuori range nel manifest: mai «sul server»', () {
      final parsed = BackupAttachment.tryFromJson({
        'id': 'a1',
        'name': 'doc.pdf',
        'kind': 'pdf',
        'mime': 'application/pdf',
        'sizeBytes': _pdfBytes.length,
        'sha256': _pdfSha,
        'uploadState': 99,
        'blobPath': null,
      });
      expect(parsed, isNotNull);
      expect(parsed!.uploadState, 2);
    });
  });

  group('DATA-06: limiti simmetrici export/import', () {
    test('i tetti dichiarati coincidono tra manifest e importazione', () {
      expect(
        ImportService.maxAttachmentBytes,
        BackupManifest.maxAttachmentBytes,
      );
      expect(ImportService.maxImportedAttachments, BackupManifest.maxItems);
      expect(ImportService.maxImportedFiles, BackupManifest.maxItems);
      expect(ImportService.maxImportedFolders, BackupManifest.maxItems);
    });

    test('il risultato export dichiara la dimensione decompressa totale', () {
      final zip = buildNotesZipWithAttachments((
        request: (
          folders: const [],
          notes: [_note('n1', 'Nota', 'corpo')],
          settings: null,
        ),
        attachments: [_attachment('a1', 'doc.pdf', bytes: _pdfBytes)],
      ));
      final archive = ZipDecoder().decodeBytes(zip.bytes);
      final declaredTotal = archive.files
          .where((f) => f.isFile)
          .fold<int>(0, (sum, f) => sum + f.size);
      expect(zip.uncompressedBytes, declaredTotal);
      expect(
        zip.uncompressedBytes,
        lessThan(ImportService.maxTotalUncompressedBytes),
      );
    });
  });

  group('DATA-08: commit con cartelle attese ed esiti per elemento', () {
    test('le cartelle sono scritte su disco prima delle note', () async {
      final zip = buildNotesZip((
        folders: [(id: 'f1', name: 'Lavoro', parentId: null)],
        notes: [_note('n1', 'Nota', 'corpo', folderId: 'f1')],
        settings: null,
      ));
      final bundle = ImportService.decodeZipBundle(zip.bytes);
      await ImportService.commitEntries(
        folders,
        notes,
        bundle.entries,
        manifestFolders: bundle.manifestFolders,
      );
      // La scrittura cartella (lenta, 5ms) precede l'inserimento note.
      expect(writeLog, ['folder:Lavoro', 'notes']);
      expect(foldersDao.rows, hasLength(1));
      expect(notesDao.rows.values.single.folderId, foldersDao.rows.keys.single);
    });

    test('limite cartelle validato prima di creare qualsiasi cosa', () async {
      final entries = [
        for (var i = 0; i <= ImportService.maxImportedFolders; i++)
          ImportEntry(
            folderPathSegments: ['Cartella $i'],
            fileName: 'nota.md',
            rawContent: 'x',
          ),
      ];
      await expectLater(
        ImportService.commitEntries(folders, notes, entries),
        throwsFormatException,
      );
      await _settle();
      expect(foldersDao.rows, isEmpty);
      expect(notesDao.rows, isEmpty);
    });

    test(
      'allegati: esiti contati per elemento, duplicati interni saltati',
      () async {
        final meta = BackupAttachment(
          id: 'a1',
          name: 'doc.pdf',
          folderId: null,
          kind: 'pdf',
          mime: 'application/pdf',
          sizeBytes: _pdfBytes.length,
          sha256: _pdfSha,
          isFavorite: false,
          isPinned: false,
          createdAt: null,
          updatedAt: null,
          uploadState: 1,
          blobPath: backupAttachmentBlobPath(_pdfSha),
        );
        var sinkCalls = 0;
        final result = await ImportService.commitEntries(
          folders,
          notes,
          const [],
          attachments: [
            ImportAttachment(meta: meta, bytes: _pdfBytes),
            // Stesso hash+nome: duplicato interno, il sink non viene chiamato.
            ImportAttachment(meta: meta, bytes: _pdfBytes),
          ],
          attachmentSink: (attachment, folderId) async {
            sinkCalls++;
            return AttachmentImportOutcome.failed;
          },
        );
        expect(sinkCalls, 1);
        expect(result.importedAttachments, 0);
        expect(result.skippedAttachments, 2);
      },
    );

    test('P1-2: scelta esplicita «importa come copie» vale anche per gli '
        'allegati duplicati', () async {
      final meta = BackupAttachment(
        id: 'a1',
        name: 'doc.pdf',
        folderId: null,
        kind: 'pdf',
        mime: 'application/pdf',
        sizeBytes: _pdfBytes.length,
        sha256: _pdfSha,
        isFavorite: false,
        isPinned: false,
        createdAt: null,
        updatedAt: null,
        uploadState: 1,
        blobPath: backupAttachmentBlobPath(_pdfSha),
      );
      var sinkCalls = 0;
      final result = await ImportService.commitEntries(
        folders,
        notes,
        const [],
        attachments: [
          ImportAttachment(meta: meta, bytes: _pdfBytes),
          ImportAttachment(meta: meta, bytes: _pdfBytes),
        ],
        attachmentSink: (attachment, folderId) async {
          sinkCalls++;
          return AttachmentImportOutcome.imported;
        },
        skipDuplicates: false,
      );
      expect(sinkCalls, 2);
      expect(result.importedAttachments, 2);
      expect(result.skippedAttachments, 0);
    });

    test('P2-7: manifest troppo profondo rifiutato prima di creare '
        'qualsiasi cartella', () async {
      final manifestFolders = [
        for (var i = 0; i < ImportService.maxFolderDepth + 5; i++)
          BackupFolder(
            id: 'f$i',
            name: 'Livello $i',
            parentId: i == 0 ? null : 'f${i - 1}',
            path: 'x',
          ),
      ];
      await expectLater(
        ImportService.commitEntries(
          folders,
          notes,
          const [],
          manifestFolders: manifestFolders,
        ),
        throwsFormatException,
      );
      await _settle();
      expect(foldersDao.rows, isEmpty);
      expect(notesDao.rows, isEmpty);
    });
  });

  group('DATA-09: manifest, Markdown e scarti dichiarati', () {
    test('Markdown modificato nello ZIP vince sul manifest', () async {
      final zip = buildNotesZip((
        folders: const [],
        notes: [_note('n1', 'Titolo', 'testo originale')],
        settings: null,
      ));
      // L'utente modifica il .md dentro lo ZIP e reimporta.
      final archive = ZipDecoder().decodeBytes(zip.bytes);
      final files = <String, List<int>>{
        for (final f in archive.files)
          if (f.isFile) f.name: f.content as List<int>,
      };
      files['Non_Catalogate/Titolo.md'] = utf8.encode(
        '# Titolo\n\ntesto MODIFICATO a mano',
      );
      final bundle = ImportService.decodeZipBundle(_zipOf(files));
      final result = await ImportService.commitEntries(
        folders,
        notes,
        bundle.entries,
        manifestFolders: bundle.manifestFolders,
      );
      await _settle();
      expect(result.markdownOverrides, 1);
      expect(notesDao.rows.values.single.content, 'testo MODIFICATO a mano');
      expect(notesDao.rows.values.single.title, 'Titolo');
    });

    test('backup non toccato: titolo/contenuto esatti dal manifest, '
        'anche con intestazione uguale al titolo', () async {
      final zip = buildNotesZip((
        folders: const [],
        notes: [
          _note('n1', 'Titolo', '# Titolo\n\ncorpo'),
          _note('n2', 'Capitolo 1/2: "Intro"', 'x'),
        ],
        settings: null,
      ));
      final bundle = ImportService.decodeZipBundle(zip.bytes);
      final result = await ImportService.commitEntries(
        folders,
        notes,
        bundle.entries,
        manifestFolders: bundle.manifestFolders,
      );
      await _settle();
      expect(result.markdownOverrides, 0);
      final imported = notesDao.rows.values.toList();
      expect(
        imported.map((r) => '${r.title}|${r.content}'),
        unorderedEquals([
          'Titolo|# Titolo\n\ncorpo',
          'Capitolo 1/2: "Intro"|x',
        ]),
      );
    });

    test('nota nel manifest senza file .md: recuperata e dichiarata', () async {
      final zip = buildNotesZip((
        folders: [(id: 'f1', name: 'Lavoro', parentId: null)],
        notes: [
          _note('n1', 'Presente', 'a', folderId: 'f1'),
          _note('n2', 'Sparita', 'contenuto salvato', folderId: 'f1'),
        ],
        settings: null,
      ));
      final archive = ZipDecoder().decodeBytes(zip.bytes);
      final files = <String, List<int>>{
        for (final f in archive.files)
          if (f.isFile && !f.name.endsWith('Sparita.md'))
            f.name: f.content as List<int>,
      };
      final bundle = ImportService.decodeZipBundle(_zipOf(files));
      expect(bundle.entries, hasLength(2));
      expect(bundle.warnings.join(), contains('recuperate dai metadati'));

      await ImportService.commitEntries(
        folders,
        notes,
        bundle.entries,
        manifestFolders: bundle.manifestFolders,
      );
      await _settle();
      final recovered = notesDao.rows.values.singleWhere(
        (r) => r.title == 'Sparita',
      );
      expect(recovered.content, 'contenuto salvato');
      expect(recovered.folderId, foldersDao.rows.keys.single);
    });

    test('file non-Markdown nello ZIP: ignorati ma dichiarati', () {
      final zip = _zipOf({
        'Nota.md': utf8.encode('# Nota\n\ncorpo'),
        'foto.jpg': [0xff, 0xd8, 0xff],
        '.DS_Store': [0],
      });
      final bundle = ImportService.decodeZipBundle(zip);
      expect(bundle.entries, hasLength(1));
      expect(bundle.warnings.join(), contains('1 file'));
    });
  });

  group('DATA-10: collisioni cartelle', () {
    test('cartelle sorelle omonime restano distinte al round-trip', () async {
      final zip = buildNotesZip((
        folders: [
          (id: 'f1', name: 'Progetti', parentId: null),
          (id: 'f2', name: 'Progetti', parentId: null),
          (id: 'f3', name: 'A/B', parentId: null),
          (id: 'f4', name: 'A:B', parentId: null),
        ],
        notes: [
          _note('n1', 'Uno', 'a', folderId: 'f1'),
          _note('n2', 'Due', 'b', folderId: 'f2'),
          _note('n3', 'Tre', 'c', folderId: 'f3'),
          _note('n4', 'Quattro', 'd', folderId: 'f4'),
        ],
        settings: null,
      ));
      // Percorsi ZIP distinti anche per le omonime.
      final mdNames = _zipNames(zip.bytes)
          .where((n) => n.endsWith('.md'))
          .toList();
      expect(mdNames.toSet(), hasLength(4));

      final bundle = ImportService.decodeZipBundle(zip.bytes);
      final result = await ImportService.commitEntries(
        folders,
        notes,
        bundle.entries,
        manifestFolders: bundle.manifestFolders,
      );
      await _settle();
      expect(result.importedFolders, 4);
      expect(
        foldersDao.rows.values.map((r) => r.name),
        unorderedEquals(['Progetti', 'Progetti', 'A/B', 'A:B']),
      );
      // Ogni nota nella sua cartella, non fuse.
      final folderOf = {
        for (final r in notesDao.rows.values) r.title: r.folderId,
      };
      expect(folderOf.values.toSet(), hasLength(4));
    });

    test('vera cartella Non_Catalogate non viene scambiata per il '
        'contenitore', () async {
      final zip = buildNotesZip((
        folders: [(id: 'f1', name: 'Non_Catalogate', parentId: null)],
        notes: [
          _note('n1', 'In cartella', 'a', folderId: 'f1'),
          _note('n2', 'Senza cartella', 'b'),
        ],
        settings: null,
      ));
      final bundle = ImportService.decodeZipBundle(zip.bytes);
      await ImportService.commitEntries(
        folders,
        notes,
        bundle.entries,
        manifestFolders: bundle.manifestFolders,
      );
      await _settle();
      expect(foldersDao.rows.values.single.name, 'Non_Catalogate');
      final inFolder = notesDao.rows.values.singleWhere(
        (r) => r.title == 'In cartella',
      );
      final atRoot = notesDao.rows.values.singleWhere(
        (r) => r.title == 'Senza cartella',
      );
      expect(inFolder.folderId, foldersDao.rows.keys.single);
      expect(atRoot.folderId, isNull);
    });

    test('reimport: cartella esistente riusata una sola volta', () async {
      final zip = buildNotesZip((
        folders: [
          (id: 'f1', name: 'Progetti', parentId: null),
          (id: 'f2', name: 'Progetti', parentId: null),
        ],
        notes: [_note('n1', 'Uno', 'a', folderId: 'f1')],
        settings: null,
      ));
      final bundle = ImportService.decodeZipBundle(zip.bytes);
      // Una "Progetti" esiste già nella libreria.
      folders.addFolder('Progetti');
      await _settle();
      final result = await ImportService.commitEntries(
        folders,
        notes,
        bundle.entries,
        manifestFolders: bundle.manifestFolders,
      );
      await _settle();
      // Una riusata, una creata distinta: totale 2, non 1 né 3.
      expect(result.importedFolders, 1);
      expect(foldersDao.rows, hasLength(2));
    });
  });

  group('DATA-13: dedup reimport', () {
    test('conteggio duplicati per id manifest e per titolo+contenuto', () {
      final zip = buildNotesZip((
        folders: const [],
        notes: [
          _note('n1', 'Uno', 'a'),
          _note('n2', 'Due', 'b'),
          _note('n3', 'Tre', 'c'),
        ],
        settings: null,
      ));
      final bundle = ImportService.decodeZipBundle(zip.bytes);
      final count = ImportService.countDuplicateEntries(
        bundle.entries,
        existingNoteIds: {'n1'},
        existingNoteKeys: {ImportService.noteDuplicateKey('Due', 'b')},
      );
      expect(count, 2);
    });

    test('skipDuplicates salta le già presenti e le conta', () async {
      final zip = buildNotesZip((
        folders: const [],
        notes: [_note('n1', 'Uno', 'a'), _note('n2', 'Due', 'b')],
        settings: null,
      ));
      final bundle = ImportService.decodeZipBundle(zip.bytes);
      final result = await ImportService.commitEntries(
        folders,
        notes,
        bundle.entries,
        manifestFolders: bundle.manifestFolders,
        existingNoteIds: {'n1', 'n2'},
        skipDuplicates: true,
      );
      await _settle();
      expect(result.importedNotes, 0);
      expect(result.skippedDuplicates, 2);
      expect(notesDao.rows, isEmpty);
    });
  });

  group('DATA-23: nomi Windows e non-UTF8', () {
    test('nomi riservati, punti finali e lunghezza in byte', () {
      expect(sanitizeFileName('CON'), 'CON_');
      expect(sanitizeFileName('aux.txt'), 'aux.txt_');
      expect(sanitizeFileName('com1'), 'com1_');
      expect(sanitizeFileName('Nota...'), 'Nota');
      expect(sanitizeFileName('Nota '), 'Nota');
      expect(sanitizeFolderName('NUL'), 'NUL_');
      final long = 'à' * 300; // 2 byte ciascuno in UTF-8
      final sanitized = sanitizeFileName(long);
      expect(utf8.encode(sanitized).length, lessThanOrEqualTo(200));
      expect(sanitized.runes.every((r) => r == 0xe0), isTrue);
    });

    test('titoli lunghi identici: percorsi univoci entro il tetto byte', () {
      final longTitle = 'Titolo ${'x' * 300}';
      final zip = buildNotesZip((
        folders: const [],
        notes: [_note('n1', longTitle, 'a'), _note('n2', longTitle, 'b')],
        settings: null,
      ));
      final mdNames = _zipNames(zip.bytes)
          .where((n) => n.endsWith('.md'))
          .toList();
      expect(mdNames.toSet(), hasLength(2));
      for (final name in mdNames) {
        final segment = name.split('/').last;
        expect(utf8.encode(segment).length, lessThanOrEqualTo(203));
      }
    });

    test('testo non-UTF8: importato ma dichiarato', () {
      // "Caffè" in Latin-1: 0xe8 non è UTF-8 valido.
      final latin1 = Uint8List.fromList([
        ...utf8.encode('# Caff'),
        0xe8,
        ...utf8.encode('\n\ncorpo'),
      ]);
      final bundle = ImportService.decodeZipBundle(_zipOf({'Nota.md': latin1}));
      expect(bundle.entries.single.hadInvalidUtf8, isTrue);
      expect(bundle.warnings.join(), contains('UTF-8'));
    });

    test(
      'manifest non-UTF8: errore esplicito, non sostituzioni silenziose',
      () {
        final zip = _zipOf({
          backupManifestFileName: [0x7b, 0xe8, 0x7d],
          'Nota.md': utf8.encode('# Nota\n\ncorpo'),
        });
        expect(() => ImportService.decodeZipBundle(zip), throwsFormatException);
      },
    );
  });
}
