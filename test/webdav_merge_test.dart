import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/features/sync/models/sync_models.dart';
import 'package:scripta/features/sync/webdav/webdav_manifest.dart';
import 'package:scripta/features/sync/webdav/webdav_merge.dart';

const t0 = 1700000000000;
const hour = 60 * 60 * 1000;
const day = 24 * hour;
const now = t0 + 30 * day;

NoteChangeDto noteDto(
  String id, {
  String title = 'Titolo',
  String content = '',
  String? folderId,
  bool isPinned = false,
  bool isFavorite = false,
  int orderIndex = 0,
  int createdAt = t0,
  int updatedAt = t0,
  int? deletedAt,
}) => NoteChangeDto(
  id: id,
  title: title,
  content: content,
  folderId: folderId,
  isFavorite: isFavorite,
  isPinned: isPinned,
  orderIndex: orderIndex,
  createdAt: createdAt,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
);

WebDavLocalNote ln(
  String id, {
  String title = 'Titolo',
  String content = 'testo',
  String? folderId,
  bool isPinned = false,
  int createdAt = t0,
  int updatedAt = t0,
  int? deletedAt,
  bool dirty = false,
  String? hash,
  int? cua,
}) => WebDavLocalNote(
  dto: noteDto(
    id,
    title: title,
    content: content,
    folderId: folderId,
    isPinned: isPinned,
    createdAt: createdAt,
    updatedAt: updatedAt,
    deletedAt: deletedAt,
  ),
  dirty: dirty,
  contentHash: hash ?? 'h-$content',
  contentUpdatedAt: cua ?? updatedAt,
  contentSizeBytes: content.length,
);

WebDavRemoteNote rn(
  String id, {
  String title = 'Titolo',
  String? folderId,
  bool isPinned = false,
  int createdAt = t0,
  int updatedAt = t0,
  int? deletedAt,
  String hash = 'h-testo',
  int? cua,
  int size = 5,
}) => WebDavRemoteNote(
  dto: noteDto(
    id,
    title: title,
    folderId: folderId,
    isPinned: isPinned,
    createdAt: createdAt,
    updatedAt: updatedAt,
    deletedAt: deletedAt,
  ),
  contentUpdatedAt: cua ?? updatedAt,
  sha256: hash,
  sizeBytes: size,
);

FolderChangeDto folderDto(
  String id, {
  String name = 'Cartella',
  String? parentId,
  int updatedAt = t0,
  int? deletedAt,
}) => FolderChangeDto(
  id: id,
  name: name,
  parentId: parentId,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
);

WebDavLocalFolder lf(
  String id, {
  String name = 'Cartella',
  String? parentId,
  int updatedAt = t0,
  int? deletedAt,
  bool dirty = false,
  List<String> descFolders = const [],
  List<String> descNotes = const [],
  List<String> descAttachments = const [],
}) => WebDavLocalFolder(
  dto: folderDto(
    id,
    name: name,
    parentId: parentId,
    updatedAt: updatedAt,
    deletedAt: deletedAt,
  ),
  dirty: dirty,
  descendantFolderIds: descFolders,
  descendantNoteIds: descNotes,
  descendantAttachmentIds: descAttachments,
);

WebDavRemoteFolder rf(
  String id, {
  String name = 'Cartella',
  String? parentId,
  int updatedAt = t0,
  int? deletedAt,
  List<String> descFolders = const [],
  List<String> descNotes = const [],
  List<String> descAttachments = const [],
}) => WebDavRemoteFolder(
  dto: folderDto(
    id,
    name: name,
    parentId: parentId,
    updatedAt: updatedAt,
    deletedAt: deletedAt,
  ),
  descendantFolderIds: descFolders,
  descendantNoteIds: descNotes,
  descendantAttachmentIds: descAttachments,
);

AttachmentChangeDto attDto(
  String id, {
  String name = 'file.pdf',
  String? folderId,
  String kind = 'pdf',
  String mime = 'application/pdf',
  String sha = 'sha-a',
  int size = 100,
  bool isPinned = false,
  int updatedAt = t0,
  int? deletedAt,
}) => AttachmentChangeDto(
  id: id,
  name: name,
  folderId: folderId,
  kind: kind,
  mime: mime,
  sizeBytes: size,
  sha256: sha,
  isFavorite: false,
  isPinned: isPinned,
  createdAt: t0,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
);

WebDavLocalAttachment la(
  String id, {
  String? folderId,
  String kind = 'pdf',
  String mime = 'application/pdf',
  String sha = 'sha-a',
  bool isPinned = false,
  int updatedAt = t0,
  int? deletedAt,
  bool dirty = false,
  bool hasLocalBlob = true,
}) => WebDavLocalAttachment(
  dto: attDto(
    id,
    folderId: folderId,
    kind: kind,
    mime: mime,
    sha: sha,
    isPinned: isPinned,
    updatedAt: updatedAt,
    deletedAt: deletedAt,
  ),
  dirty: dirty,
  hasLocalBlob: hasLocalBlob,
);

WebDavRemoteAttachment ra(
  String id, {
  String? folderId,
  String sha = 'sha-a',
  bool isPinned = false,
  int updatedAt = t0,
  int? deletedAt,
}) => WebDavRemoteAttachment(
  dto: attDto(
    id,
    folderId: folderId,
    sha: sha,
    isPinned: isPinned,
    updatedAt: updatedAt,
    deletedAt: deletedAt,
  ),
);

WebDavBaseNote baseNote(
  String id, {
  String title = 'Titolo',
  String? folderId,
  bool isPinned = false,
  String hash = 'h-testo',
  int cua = t0,
  int updatedAt = t0,
  int? deletedAt,
}) {
  final dto = noteDto(
    id,
    title: title,
    folderId: folderId,
    isPinned: isPinned,
    updatedAt: updatedAt,
    deletedAt: deletedAt,
  );
  return WebDavBaseNote(
    contentHash: hash,
    contentUpdatedAt: cua,
    metadataFingerprint: webDavNoteMetadataFingerprint(dto),
    metadataUpdatedAt: updatedAt,
    deleted: deletedAt != null,
  );
}

WebDavBaseFolder baseFolder(
  String id, {
  String name = 'Cartella',
  String? parentId,
  int updatedAt = t0,
  int? deletedAt,
}) {
  final dto = folderDto(
    id,
    name: name,
    parentId: parentId,
    updatedAt: updatedAt,
    deletedAt: deletedAt,
  );
  return WebDavBaseFolder(
    metadataFingerprint: webDavFolderMetadataFingerprint(dto),
    updatedAt: updatedAt,
    deleted: deletedAt != null,
  );
}

WebDavBaseAttachment baseAtt(
  String id, {
  String? folderId,
  String sha = 'sha-a',
  int updatedAt = t0,
  int? deletedAt,
}) {
  final dto = attDto(
    id,
    folderId: folderId,
    sha: sha,
    updatedAt: updatedAt,
    deletedAt: deletedAt,
  );
  return WebDavBaseAttachment(
    metadataFingerprint: webDavAttachmentMetadataFingerprint(dto),
    metaFingerprint: webDavAttachmentMetaFingerprint(dto),
    updatedAt: updatedAt,
    deleted: deletedAt != null,
    sha256: sha,
  );
}

WebDavRemoteFile noteFile(
  String id, {
  String etag = 'e1',
  int size = 5,
  int mtime = t0,
}) => WebDavRemoteFile(
  path: 'notes/$id.md',
  etag: etag,
  sizeBytes: size,
  mtimeMillis: mtime,
);

WebDavRemoteFile attFile(
  String id, {
  String ext = 'pdf',
  String etag = 'e1',
  int size = 100,
  int mtime = t0,
}) => WebDavRemoteFile(
  path: 'attachments/$id.$ext',
  etag: etag,
  sizeBytes: size,
  mtimeMillis: mtime,
);

WebDavBaseState baseWith({
  Map<String, WebDavBaseNote> notes = const {},
  Map<String, WebDavBaseFolder> folders = const {},
  Map<String, WebDavBaseAttachment> attachments = const {},
  WebDavOrderingSnapshot? ordering,
  Map<String, WebDavRemoteFileFingerprint> files = const {},
}) => WebDavBaseState(
  notes: notes,
  folders: folders,
  attachments: attachments,
  ordering: ordering,
  files: files,
);

WebDavMergePlan plan({
  List<WebDavLocalFolder> localFolders = const [],
  List<WebDavLocalNote> localNotes = const [],
  List<WebDavLocalAttachment> localAttachments = const [],
  List<WebDavRemoteFolder> remoteFolders = const [],
  List<WebDavRemoteNote> remoteNotes = const [],
  List<WebDavRemoteAttachment> remoteAttachments = const [],
  WebDavOrderingSnapshot? remoteOrdering,
  int generation = 1,
  int generatedAt = t0,
  WebDavBaseState base = const WebDavBaseState(),
  List<WebDavRemoteFile> files = const [],
  WebDavOrderingSnapshot? localOrdering,
  bool syncOrdering = true,
  bool massDeletionConfirmed = false,
  bool manifestCreatedOrRebuilt = false,
  Set<String> previousManifestPaths = const {},
  Map<String, String> verifiedExternal = const {},
  Map<String, int> verifiedSizes = const {},
  Set<String> blockedNotes = const {},
  Set<String> blockedAttachments = const {},
  int nowMillis = now,
  WebDavMergeOptions options = const WebDavMergeOptions(),
}) => planWebDavMerge(
  WebDavMergeInput(
    localFolders: localFolders,
    localNotes: localNotes,
    localAttachments: localAttachments,
    remoteManifest: WebDavManifestSnapshot(
      generation: generation,
      generatedAt: generatedAt,
      folders: remoteFolders,
      notes: remoteNotes,
      attachments: remoteAttachments,
      ordering: remoteOrdering,
    ),
    base: base,
    remoteFiles: files,
    nowMillis: nowMillis,
    localOrdering: localOrdering,
    syncOrdering: syncOrdering,
    massDeletionConfirmed: massDeletionConfirmed,
    manifestCreatedOrRebuilt: manifestCreatedOrRebuilt,
    previousManifestPaths: previousManifestPaths,
    verifiedExternalContentHashes: verifiedExternal,
    verifiedExternalContentSizes: verifiedSizes,
    blockedExternalNoteIds: blockedNotes,
    blockedExternalAttachmentIds: blockedAttachments,
    options: options,
  ),
);

bool hasWarning(WebDavMergePlan p, WebDavWarningCode code) =>
    p.warnings.any((w) => w.code == code);

void main() {
  group('base: propagazione semplice', () {
    test('no-op identico con base', () {
      final p = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1')],
        base: baseWith(
          notes: {'n1': baseNote('n1')},
          files: {
            'notes/n1.md': const WebDavRemoteFileFingerprint(
              etag: 'e1',
              sizeBytes: 5,
              mtimeMillis: t0,
            ),
          },
        ),
        files: [noteFile('n1')],
      );
      expect(p.canExecute, isTrue);
      expect(p.isNoOp, isTrue);
      expect(p.manifestWriteNeeded, isFalse);
      expect(p.resultingManifest.generation, 1);
    });

    test('nota locale nuova: upload + manifest + markClean + base', () {
      final p = plan(localNotes: [ln('n1', dirty: true)], generation: 0);
      expect(p.uploads.single.entityId, 'n1');
      expect(p.uploads.single.path, 'notes/n1.md');
      expect(p.manifestWriteNeeded, isTrue);
      expect(p.resultingManifest.generation, 1);
      expect(p.resultingManifest.notes.single.sha256, 'h-testo');
      expect(p.markCleanAfterSuccess.noteIds, ['n1']);
      expect(p.nextBaseState.notes['n1']!.contentHash, 'h-testo');
      expect(p.baseFileFingerprintsPendingUpload, ['notes/n1.md']);
    });

    test('nota remota nuova: download + apply', () {
      final p = plan(remoteNotes: [rn('n1')], files: [noteFile('n1')]);
      expect(p.downloads.single.reason, WebDavDownloadReason.remoteContent);
      expect(p.downloads.single.expectedSha256, 'h-testo');
      expect(
        p.applyNotes.single.contentSource,
        WebDavContentSource.remoteManifest,
      );
      expect(p.manifestWriteNeeded, isFalse);
    });

    test('primo sync unione librerie disgiunte', () {
      final p = plan(
        localNotes: [ln('a', dirty: true)],
        remoteNotes: [rn('b')],
        files: [noteFile('b')],
      );
      expect(p.uploads.map((u) => u.entityId), ['a']);
      expect(p.downloads.map((d) => d.entityId), ['b']);
      expect(p.resultingManifest.notes.map((n) => n.dto.id), ['a', 'b']);
      expect(p.conflictCopies, isEmpty);
    });

    test('edit locale pulito da base: upload senza copia', () {
      final p = plan(
        localNotes: [
          ln('n1', content: 'nuovo', dirty: true, updatedAt: t0 + hour),
        ],
        remoteNotes: [rn('n1')],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
      );
      expect(p.uploads.single.sha256, 'h-nuovo');
      expect(p.conflictCopies, isEmpty);
      expect(p.applyNotes, isEmpty);
    });

    test('edit remoto da base: download senza copia', () {
      final p = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1', hash: 'h-nuovo', updatedAt: t0 + hour, size: 5)],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1', etag: 'e2')],
      );
      expect(p.downloads.single.expectedSha256, 'h-nuovo');
      expect(p.conflictCopies, isEmpty);
      expect(p.applyNotes.single.contentHash, 'h-nuovo');
    });
  });

  group('conflitti contenuto due dispositivi', () {
    test('entrambi divergenti, remoto più recente: copia locale', () {
      final p = plan(
        localNotes: [
          ln('n1', content: 'locale', dirty: true, updatedAt: t0 + hour),
        ],
        remoteNotes: [
          rn('n1', hash: 'h-remoto', updatedAt: t0 + 2 * hour, size: 6),
        ],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1', etag: 'e2', size: 6)],
      );
      expect(p.conflictCopies.single.loserSide, WebDavSide.local);
      expect(p.conflictCopies.single.contentHash, 'h-locale');
      expect(p.downloads.single.reason, WebDavDownloadReason.remoteContent);
      expect(p.applyNotes.single.contentHash, 'h-remoto');
      expect(p.uploads, isEmpty);
      expect(hasWarning(p, WebDavWarningCode.contentConflict), isTrue);
    });

    test('entrambi divergenti, locale più recente: copia remota scaricata', () {
      final p = plan(
        localNotes: [
          ln('n1', content: 'locale', dirty: true, updatedAt: t0 + 2 * hour),
        ],
        remoteNotes: [
          rn('n1', hash: 'h-remoto', updatedAt: t0 + hour, size: 6),
        ],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1', etag: 'e2', size: 6)],
      );
      expect(p.conflictCopies.single.loserSide, WebDavSide.remote);
      expect(
        p.downloads.single.reason,
        WebDavDownloadReason.remoteConflictCopy,
      );
      expect(p.downloads.single.expectedSha256, 'h-remoto');
      expect(p.uploads.single.sha256, 'h-locale');
      expect(p.resultingManifest.notes.single.sha256, 'h-locale');
    });

    test('parità timestamp hash diversi: conflitto, hash maggiore vince', () {
      final localWins = plan(
        localNotes: [
          ln(
            'n1',
            content: 'x',
            hash: 'bbb',
            dirty: true,
            updatedAt: t0 + hour,
          ),
        ],
        remoteNotes: [rn('n1', hash: 'aaa', updatedAt: t0 + hour, size: 1)],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1', size: 1)],
      );
      expect(localWins.conflictCopies.single.loserSide, WebDavSide.remote);
      expect(localWins.uploads.single.sha256, 'bbb');

      final remoteWins = plan(
        localNotes: [
          ln(
            'n1',
            content: 'x',
            hash: 'aaa',
            dirty: true,
            updatedAt: t0 + hour,
          ),
        ],
        remoteNotes: [rn('n1', hash: 'bbb', updatedAt: t0 + hour, size: 1)],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1', size: 1)],
      );
      expect(remoteWins.conflictCopies.single.loserSide, WebDavSide.local);
      expect(remoteWins.applyNotes.single.contentHash, 'bbb');
    });

    test('stesso id senza base contenuti diversi: conflitto con copia', () {
      final p = plan(
        localNotes: [ln('n1', content: 'locale', dirty: true, updatedAt: t0)],
        remoteNotes: [
          rn('n1', hash: 'h-remoto', updatedAt: t0 + hour, size: 6),
        ],
        files: [noteFile('n1', size: 6)],
      );
      expect(p.conflictCopies.single.loserSide, WebDavSide.local);
    });

    test('simulazione due dispositivi sequenziale', () {
      // Base comune, A edita e sincronizza, B aveva editato offline prima.
      final base = baseWith(
        notes: {'n1': baseNote('n1')},
        files: {
          'notes/n1.md': const WebDavRemoteFileFingerprint(
            etag: 'e1',
            sizeBytes: 5,
            mtimeMillis: t0,
          ),
        },
      );
      final planA = plan(
        localNotes: [
          ln('n1', content: 'da-A', dirty: true, updatedAt: t0 + 2 * hour),
        ],
        remoteNotes: [rn('n1')],
        base: base,
        files: [noteFile('n1')],
      );
      expect(planA.uploads.single.sha256, 'h-da-A');
      final manifestAfterA = planA.resultingManifest;
      final planB = planWebDavMerge(
        WebDavMergeInput(
          localNotes: [
            ln('n1', content: 'da-B', dirty: true, updatedAt: t0 + hour),
          ],
          remoteManifest: manifestAfterA,
          base: base,
          remoteFiles: [
            noteFile('n1', etag: 'e2', size: 4, mtime: t0 + 2 * hour),
          ],
          nowMillis: now,
        ),
      );
      expect(planB.conflictCopies.single.loserSide, WebDavSide.local);
      expect(planB.conflictCopies.single.contentHash, 'h-da-B');
      expect(planB.applyNotes.single.contentHash, 'h-da-A');
      expect(planB.manifestWriteNeeded, isFalse);
    });
  });

  group('content_updated_at separato dai metadati', () {
    test('pin locale vs edit testo remoto: entrambi sopravvivono', () {
      final p = plan(
        localNotes: [
          ln('n1', isPinned: true, dirty: true, updatedAt: t0 + hour),
        ],
        remoteNotes: [
          rn(
            'n1',
            hash: 'h-nuovo',
            updatedAt: t0 + 2 * hour,
            cua: t0 + 2 * hour,
          ),
        ],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1', etag: 'e2')],
      );
      expect(p.conflictCopies, isEmpty);
      expect(p.downloads.single.expectedSha256, 'h-nuovo');
      expect(p.applyNotes.single.dto.isPinned, isTrue);
      expect(p.applyNotes.single.contentHash, 'h-nuovo');
      expect(p.uploads, isEmpty);
      // Il pin entra nel manifest risultante.
      expect(p.manifestWriteNeeded, isTrue);
      expect(p.resultingManifest.notes.single.dto.isPinned, isTrue);
      expect(p.resultingManifest.notes.single.sha256, 'h-nuovo');
    });

    test('edit testo locale vs pin remoto: upload + apply metadati', () {
      final p = plan(
        localNotes: [
          ln('n1', content: 'nuovo', dirty: true, updatedAt: t0 + hour),
        ],
        remoteNotes: [rn('n1', isPinned: true, updatedAt: t0 + 2 * hour)],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
      );
      expect(p.conflictCopies, isEmpty);
      expect(p.uploads.single.sha256, 'h-nuovo');
      expect(p.applyNotes.single.dto.isPinned, isTrue);
      expect(p.applyNotes.single.contentSource, WebDavContentSource.local);
      expect(p.resultingManifest.notes.single.dto.isPinned, isTrue);
      expect(p.resultingManifest.notes.single.sha256, 'h-nuovo');
      expect(p.resultingManifest.notes.single.contentUpdatedAt, t0 + hour);
    });

    test('rinomina concorrente solo metadati: LWW senza copia', () {
      final p = plan(
        localNotes: [
          ln('n1', title: 'Locale', dirty: true, updatedAt: t0 + hour),
        ],
        remoteNotes: [rn('n1', title: 'Remoto', updatedAt: t0 + 2 * hour)],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
      );
      expect(p.conflictCopies, isEmpty);
      expect(p.applyNotes.single.dto.title, 'Remoto');
      expect(hasWarning(p, WebDavWarningCode.metadataConflict), isTrue);
    });
  });

  group('tombstone e delete-vs-edit', () {
    test('tombstone remoto su locale pulita: apply + delete file post', () {
      final p = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1', updatedAt: t0 + hour, deletedAt: t0 + hour)],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
      );
      expect(p.applyNotes.single.dto.deletedAt, t0 + hour);
      expect(p.postManifestFileDeletions.single.path, 'notes/n1.md');
      expect(
        p.postManifestFileDeletions.single.reason,
        WebDavFileDeletionReason.tombstone,
      );
      expect(p.massDeletionGuard.triggered, isFalse);
      expect(p.nextBaseState.notes['n1']!.deleted, isTrue);
      expect(p.conflictCopies, isEmpty);
    });

    test('tombstone locale dirty: manifest, purge e markClean', () {
      final p = plan(
        localNotes: [
          ln('n1', dirty: true, updatedAt: t0 + hour, deletedAt: t0 + hour),
        ],
        remoteNotes: [rn('n1')],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
      );
      expect(p.resultingManifest.notes.single.dto.deletedAt, t0 + hour);
      expect(p.postManifestFileDeletions.single.path, 'notes/n1.md');
      expect(p.purgeLocalTombstonesAfterSuccess.noteIds, ['n1']);
      expect(p.markCleanAfterSuccess.noteIds, ['n1']);
      expect(p.uploads, isEmpty);
    });

    test('edit locale più recente di tombstone remoto: risorge', () {
      final p = plan(
        localNotes: [
          ln('n1', content: 'nuovo', dirty: true, updatedAt: t0 + 2 * hour),
        ],
        remoteNotes: [rn('n1', updatedAt: t0 + hour, deletedAt: t0 + hour)],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
      );
      expect(p.resultingManifest.notes.single.dto.deletedAt, isNull);
      expect(p.uploads.single.sha256, 'h-nuovo');
      expect(p.conflictCopies, isEmpty);
      expect(hasWarning(p, WebDavWarningCode.deleteVsEdit), isTrue);
    });

    test('tombstone remoto più recente di edit locale: copia locale', () {
      final p = plan(
        localNotes: [
          ln('n1', content: 'nuovo', dirty: true, updatedAt: t0 + hour),
        ],
        remoteNotes: [
          rn('n1', updatedAt: t0 + 2 * hour, deletedAt: t0 + 2 * hour),
        ],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
      );
      expect(p.applyNotes.single.dto.deletedAt, t0 + 2 * hour);
      expect(p.conflictCopies.single.loserSide, WebDavSide.local);
      expect(p.conflictCopies.single.contentHash, 'h-nuovo');
    });

    test('delete vs pin-only: tombstone vince senza copia', () {
      final p = plan(
        localNotes: [
          ln('n1', isPinned: true, dirty: true, updatedAt: t0 + hour),
        ],
        remoteNotes: [
          rn('n1', updatedAt: t0 + 2 * hour, deletedAt: t0 + 2 * hour),
        ],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
      );
      expect(p.applyNotes.single.dto.deletedAt, t0 + 2 * hour);
      expect(p.conflictCopies, isEmpty);
    });

    test('assenza dal manifest di nota pulita nota alla base: cancellata', () {
      final p = plan(
        localNotes: [ln('n1')],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        generatedAt: t0 + hour,
      );
      expect(p.applyNotes.single.dto.deletedAt, t0 + hour);
      expect(
        hasWarning(p, WebDavWarningCode.remoteDeletionImpliedByAbsence),
        isTrue,
      );
      expect(p.resultingManifest.notes.single.dto.deletedAt, t0 + hour);
    });

    test('nota pulita non in base assente remoto: unione, non cancellata', () {
      final p = plan(localNotes: [ln('n1')]);
      expect(p.applyNotes, isEmpty);
      expect(p.uploads.single.entityId, 'n1');
    });

    test('file tombstone con size incoerente: non cancellato, segnalato', () {
      final p = plan(
        remoteNotes: [rn('n1', updatedAt: t0 + hour, deletedAt: t0 + hour)],
        files: [noteFile('n1', size: 99)],
      );
      expect(p.postManifestFileDeletions, isEmpty);
      expect(p.orphanFilesToReport.single.path, 'notes/n1.md');
      expect(p.orphanFilesToReport.single.known, isTrue);
    });
  });

  group('cascata cartelle', () {
    test('tombstone cartella remoto forza discendente registrato pulito', () {
      final p = plan(
        localFolders: [lf('f1')],
        localNotes: [ln('n1', folderId: 'f1')],
        remoteFolders: [
          rf(
            'f1',
            updatedAt: t0 + hour,
            deletedAt: t0 + hour,
            descNotes: ['n1'],
          ),
        ],
        remoteNotes: [rn('n1', folderId: 'f1')],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          notes: {'n1': baseNote('n1', folderId: 'f1')},
        ),
        files: [noteFile('n1')],
      );
      expect(p.forcedCascadeTombstones.single.entityId, 'n1');
      expect(p.applyNotes.single.dto.deletedAt, t0 + hour);
      expect(p.conflictCopies, isEmpty);
      expect(p.postManifestFileDeletions.single.path, 'notes/n1.md');
      expect(p.resultingManifest.notes.single.dto.deletedAt, isNotNull);
    });

    test('discendente registrato editato in locale: forzato con copia', () {
      final p = plan(
        localFolders: [lf('f1')],
        localNotes: [
          ln(
            'n1',
            folderId: 'f1',
            content: 'editato',
            dirty: true,
            updatedAt: t0 + 5 * hour,
          ),
        ],
        remoteFolders: [
          rf(
            'f1',
            updatedAt: t0 + hour,
            deletedAt: t0 + hour,
            descNotes: ['n1'],
          ),
        ],
        remoteNotes: [rn('n1', folderId: 'f1')],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          notes: {'n1': baseNote('n1', folderId: 'f1')},
        ),
        files: [noteFile('n1')],
      );
      // Forzato a prescindere da updatedAt più recente dell'edit.
      expect(p.applyNotes.single.dto.deletedAt, t0 + hour);
      expect(p.conflictCopies.single.loserSide, WebDavSide.local);
      expect(p.conflictCopies.single.folderId, isNull);
    });

    test('nota apparsa dopo in cartella cancellata: salvata in radice', () {
      final p = plan(
        localFolders: [lf('f1')],
        remoteFolders: [
          rf(
            'f1',
            updatedAt: t0 + hour,
            deletedAt: t0 + hour,
            descNotes: ['vecchia'],
          ),
        ],
        remoteNotes: [rn('nuova', folderId: 'f1', updatedAt: t0 + 2 * hour)],
        base: baseWith(folders: {'f1': baseFolder('f1')}),
        files: [noteFile('nuova')],
      );
      expect(p.rescuedToRoot.single.entityId, 'nuova');
      expect(p.rescuedToRoot.single.reason, WebDavRescueReason.folderTombstone);
      expect(p.applyNotes.single.dto.folderId, isNull);
      expect(p.applyNotes.single.dto.deletedAt, isNull);
      final manifestNote = p.resultingManifest.notes.firstWhere(
        (n) => n.dto.id == 'nuova',
      );
      expect(manifestNote.dto.folderId, isNull);
      // La vecchia registrata assente ovunque resta tombstone nel manifest.
      final old = p.resultingManifest.notes.firstWhere(
        (n) => n.dto.id == 'vecchia',
      );
      expect(old.dto.deletedAt, isNotNull);
    });

    test('nota locale dirty in cartella cancellata non registrata: radice', () {
      final p = plan(
        localFolders: [lf('f1')],
        localNotes: [
          ln('n1', folderId: 'f1', dirty: true, updatedAt: t0 + 2 * hour),
        ],
        remoteFolders: [rf('f1', updatedAt: t0 + hour, deletedAt: t0 + hour)],
        base: baseWith(folders: {'f1': baseFolder('f1')}),
      );
      expect(p.rescuedToRoot.single.entityId, 'n1');
      expect(p.uploads.single.entityId, 'n1');
      expect(p.applyNotes.single.dto.folderId, isNull);
      expect(p.resultingManifest.notes.single.dto.folderId, isNull);
    });

    test('cancellazione cartella locale forza discendente remoto editato', () {
      final p = plan(
        localFolders: [
          lf(
            'f1',
            dirty: true,
            updatedAt: t0 + hour,
            deletedAt: t0 + hour,
            descNotes: ['n1'],
          ),
        ],
        localNotes: [ln('n1', folderId: 'f1')],
        remoteFolders: [rf('f1')],
        remoteNotes: [
          rn(
            'n1',
            folderId: 'f1',
            hash: 'h-remoto',
            updatedAt: t0 + 2 * hour,
            size: 6,
          ),
        ],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          notes: {'n1': baseNote('n1', folderId: 'f1')},
        ),
        files: [noteFile('n1', etag: 'e2', size: 6)],
      );
      expect(p.forcedCascadeTombstones.single.sourceSide, WebDavSide.local);
      expect(p.conflictCopies.single.loserSide, WebDavSide.remote);
      expect(
        p.downloads.single.reason,
        WebDavDownloadReason.remoteConflictCopy,
      );
      expect(p.resultingManifest.folders.single.dto.deletedAt, t0 + hour);
      expect(p.resultingManifest.folders.single.descendantNoteIds, ['n1']);
      expect(p.postManifestFileDeletions.single.path, 'notes/n1.md');
    });

    test('cascata annidata: sottocartella forzata forza i suoi registrati', () {
      final p = plan(
        localFolders: [
          lf('root'),
          lf('sub', parentId: 'root'),
        ],
        localNotes: [ln('n1', folderId: 'sub')],
        remoteFolders: [
          rf(
            'root',
            updatedAt: t0 + hour,
            deletedAt: t0 + hour,
            descFolders: ['sub'],
          ),
          rf('sub', parentId: 'root', descNotes: ['n1']),
        ],
        remoteNotes: [rn('n1', folderId: 'sub')],
        base: baseWith(
          folders: {
            'root': baseFolder('root'),
            'sub': baseFolder('sub', parentId: 'root'),
          },
          notes: {'n1': baseNote('n1', folderId: 'sub')},
        ),
        files: [noteFile('n1')],
      );
      final forcedIds = p.forcedCascadeTombstones.map((f) => f.entityId);
      expect(forcedIds, containsAll(['sub', 'n1']));
      expect(p.applyNotes.single.dto.deletedAt, isNotNull);
    });

    test('allegato registrato forzato senza copia', () {
      final p = plan(
        localFolders: [lf('f1')],
        localAttachments: [la('a1', folderId: 'f1')],
        remoteFolders: [
          rf(
            'f1',
            updatedAt: t0 + hour,
            deletedAt: t0 + hour,
            descAttachments: ['a1'],
          ),
        ],
        remoteAttachments: [ra('a1', folderId: 'f1')],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          attachments: {'a1': baseAtt('a1', folderId: 'f1')},
        ),
        files: [attFile('a1')],
      );
      expect(
        p.forcedCascadeTombstones.single.kind,
        WebDavMergeEntityKind.attachment,
      );
      expect(p.applyAttachments.single.dto.deletedAt, t0 + hour);
      expect(p.postManifestFileDeletions.single.path, 'attachments/a1.pdf');
      expect(p.conflictCopies, isEmpty);
    });

    test('riferimento cartella inesistente: radice con avviso', () {
      final p = plan(localNotes: [ln('n1', folderId: 'fantasma', dirty: true)]);
      expect(p.rescuedToRoot.single.reason, WebDavRescueReason.danglingFolder);
      expect(p.resultingManifest.notes.single.dto.folderId, isNull);
    });

    test('ciclo parent cartelle spezzato deterministicamente', () {
      final p = plan(
        localFolders: [
          lf('a', parentId: 'b', dirty: true),
          lf('b', parentId: 'a', dirty: true),
        ],
      );
      expect(p.rescuedToRoot.single.entityId, 'a');
      expect(p.rescuedToRoot.single.reason, WebDavRescueReason.folderCycle);
      final a = p.resultingManifest.folders.firstWhere((f) => f.dto.id == 'a');
      final b = p.resultingManifest.folders.firstWhere((f) => f.dto.id == 'b');
      expect(a.dto.parentId, isNull);
      expect(b.dto.parentId, 'a');
    });
  });

  group('modifiche esterne .md', () {
    WebDavBaseState externalBase() => baseWith(
      notes: {'n1': baseNote('n1')},
      files: {
        'notes/n1.md': const WebDavRemoteFileFingerprint(
          etag: 'e1',
          sizeBytes: 5,
          mtimeMillis: t0,
        ),
      },
    );

    test('fingerprint cambiata a manifest invariato: verifica richiesta', () {
      final p = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1')],
        base: externalBase(),
        files: [noteFile('n1', etag: 'e2', size: 9, mtime: t0 + hour)],
      );
      expect(p.requiresExternalVerification, isTrue);
      expect(p.canExecute, isFalse);
      expect(
        p.downloads.single.reason,
        WebDavDownloadReason.externalVerification,
      );
      expect(p.downloads.single.expectedSha256, 'h-testo');
      expect(
        hasWarning(p, WebDavWarningCode.externalNoteModifiedSuspected),
        isTrue,
      );
    });

    test(
      'verificata, locale invariato: applica esterno, manifest aggiornato',
      () {
        final p = plan(
          localNotes: [ln('n1')],
          remoteNotes: [rn('n1')],
          base: externalBase(),
          files: [noteFile('n1', etag: 'e2', size: 9, mtime: t0 + hour)],
          verifiedExternal: {'n1': 'h-esterno'},
        );
        expect(p.canExecute, isTrue);
        expect(
          p.applyNotes.single.contentSource,
          WebDavContentSource.externalFile,
        );
        expect(p.applyNotes.single.contentHash, 'h-esterno');
        // Titolo invariato: vive nel manifest.
        expect(p.applyNotes.single.dto.title, 'Titolo');
        expect(p.resultingManifest.notes.single.sha256, 'h-esterno');
        expect(p.resultingManifest.notes.single.sizeBytes, 9);
        expect(p.resultingManifest.notes.single.contentUpdatedAt, t0 + hour);
        expect(p.downloads, isEmpty);
        expect(p.uploads, isEmpty);
        expect(hasWarning(p, WebDavWarningCode.externalNoteModified), isTrue);
      },
    );

    test('verificata ma hash uguale al manifest: nessun esterno', () {
      final p = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1')],
        base: externalBase(),
        files: [noteFile('n1', etag: 'e2')],
        verifiedExternal: {'n1': 'h-testo'},
      );
      expect(p.isNoOp, isTrue);
    });

    test('esterno vs edit locale più recente: locale vince, copia esterno', () {
      final p = plan(
        localNotes: [
          ln('n1', content: 'locale', dirty: true, updatedAt: t0 + 2 * hour),
        ],
        remoteNotes: [rn('n1')],
        base: externalBase(),
        files: [noteFile('n1', etag: 'e2', size: 9, mtime: t0 + hour)],
        verifiedExternal: {'n1': 'h-esterno'},
      );
      expect(p.conflictCopies.single.loserSide, WebDavSide.external);
      expect(p.conflictCopies.single.contentHash, 'h-esterno');
      expect(p.uploads.single.sha256, 'h-locale');
      expect(p.resultingManifest.notes.single.sha256, 'h-locale');
    });

    test('esterno vs edit locale più vecchio: esterno vince, copia locale', () {
      final p = plan(
        localNotes: [
          ln('n1', content: 'locale', dirty: true, updatedAt: t0 + hour),
        ],
        remoteNotes: [rn('n1')],
        base: externalBase(),
        files: [noteFile('n1', etag: 'e2', size: 9, mtime: t0 + 2 * hour)],
        verifiedExternal: {'n1': 'h-esterno'},
      );
      expect(p.conflictCopies.single.loserSide, WebDavSide.local);
      expect(
        p.applyNotes.single.contentSource,
        WebDavContentSource.externalFile,
      );
      expect(p.uploads, isEmpty);
    });

    test('cancellazione esterna file: ripristino da locale con avviso', () {
      final p = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1')],
        base: externalBase(),
        files: const [],
      );
      expect(
        p.uploads.single.reason,
        WebDavUploadReason.restoreMissingRemoteFile,
      );
      expect(hasWarning(p, WebDavWarningCode.externalNoteDeleted), isTrue);
      expect(p.applyNotes, isEmpty);
    });

    test('file mancante e vincitore remoto: blocco riparabile', () {
      final p = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1', hash: 'h-nuovo', updatedAt: t0 + hour)],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: const [],
      );
      expect(p.applyNotes, isEmpty);
      expect(p.uploads, isEmpty);
      // Manifest non revertito al contenuto locale.
      expect(p.resultingManifest.notes.single.sha256, 'h-nuovo');
      expect(p.manifestWriteNeeded, isFalse);
      // Base non avanzata: il giro dopo riprova.
      expect(p.nextBaseState.notes['n1']!.contentHash, 'h-testo');
      expect(hasWarning(p, WebDavWarningCode.missingRemoteNoteFile), isTrue);
    });

    test('voce remota attiva senza file né locale: errore, niente apply', () {
      final p = plan(remoteNotes: [rn('n1')], files: const []);
      expect(p.applyNotes, isEmpty);
      expect(p.downloads, isEmpty);
      expect(p.resultingManifest.notes.single.sha256, 'h-testo');
      expect(hasWarning(p, WebDavWarningCode.missingRemoteNoteFile), isTrue);
    });
  });

  group('guardia cancellazione di massa', () {
    List<WebDavLocalNote> cleanNotes(int n) => [
      for (var i = 0; i < n; i++) ln('n$i'),
    ];
    Map<String, WebDavBaseNote> baseNotes(int n) => {
      for (var i = 0; i < n; i++) 'n$i': baseNote('n$i'),
    };

    test('oltre 50% categoria: conferma richiesta, poi eseguibile', () {
      final remote = [
        for (var i = 0; i < 20; i++)
          rn(
            'n$i',
            updatedAt: i < 11 ? t0 + hour : t0,
            deletedAt: i < 11 ? t0 + hour : null,
          ),
      ];
      final files = [for (var i = 0; i < 20; i++) noteFile('n$i')];
      final p = plan(
        localNotes: cleanNotes(20),
        remoteNotes: remote,
        base: baseWith(notes: baseNotes(20)),
        files: files,
      );
      expect(p.massDeletionGuard.triggered, isTrue);
      expect(p.massDeletionGuard.notesToDelete, 11);
      expect(p.massDeletionGuard.activeNotes, 20);
      expect(p.massDeletionGuard.cleanActiveNotes, 20); // alias legacy
      expect(p.requiresMassDeletionConfirmation, isTrue);
      expect(p.canExecute, isFalse);

      final confirmed = plan(
        localNotes: cleanNotes(20),
        remoteNotes: remote,
        base: baseWith(notes: baseNotes(20)),
        files: files,
        massDeletionConfirmed: true,
      );
      expect(confirmed.canExecute, isTrue);
      expect(confirmed.applyNotes.length, 11);
    });

    test('oltre soglia assoluta anche sotto 50%', () {
      final remote = [
        for (var i = 0; i < 300; i++)
          rn(
            'n$i',
            updatedAt: i < 101 ? t0 + hour : t0,
            deletedAt: i < 101 ? t0 + hour : null,
          ),
      ];
      final p = plan(
        localNotes: cleanNotes(300),
        remoteNotes: remote,
        base: baseWith(notes: baseNotes(300)),
        files: [for (var i = 0; i < 300; i++) noteFile('n$i')],
      );
      expect(p.massDeletionGuard.totalToDelete, 101);
      expect(p.massDeletionGuard.triggered, isTrue);
    });

    test('cancellazione piccola non chiede conferma', () {
      final p = plan(
        localNotes: cleanNotes(2),
        remoteNotes: [
          rn('n0', updatedAt: t0 + hour, deletedAt: t0 + hour),
          rn('n1'),
        ],
        base: baseWith(notes: baseNotes(2)),
        files: [noteFile('n0'), noteFile('n1')],
      );
      expect(p.massDeletionGuard.triggered, isFalse);
      expect(p.canExecute, isTrue);
    });

    test('manifest ostile vuoto contro base piena: guardia scatta', () {
      final p = plan(
        localNotes: cleanNotes(20),
        base: baseWith(notes: baseNotes(20)),
        generatedAt: t0 + hour,
      );
      expect(p.massDeletionGuard.notesToDelete, 20);
      expect(p.massDeletionGuard.triggered, isTrue);
      expect(p.canExecute, isFalse);
    });

    test('cancellazioni locali dirty non contano nella guardia', () {
      final p = plan(
        localNotes: [
          for (var i = 0; i < 20; i++)
            ln('n$i', dirty: true, updatedAt: t0 + hour, deletedAt: t0 + hour),
        ],
        remoteNotes: [for (var i = 0; i < 20; i++) rn('n$i')],
        base: baseWith(notes: baseNotes(20)),
        files: [for (var i = 0; i < 20; i++) noteFile('n$i')],
      );
      expect(p.massDeletionGuard.totalToDelete, 0);
      expect(p.canExecute, isTrue);
    });
  });

  group('orfani, temporanei, skew', () {
    test('sconosciuto segnalato mai cancellato; noto vecchio cancellato', () {
      final p = plan(
        files: [
          const WebDavRemoteFile(
            path: 'notes/sconosciuta.md',
            sizeBytes: 10,
            mtimeMillis: t0 - 90 * day,
          ),
          const WebDavRemoteFile(
            path: 'notes/vecchia.md',
            sizeBytes: 10,
            mtimeMillis: now - 31 * day,
          ),
          const WebDavRemoteFile(
            path: 'notes/giovane.md',
            sizeBytes: 10,
            mtimeMillis: now - day,
          ),
          const WebDavRemoteFile(path: 'altro.txt', sizeBytes: 1),
        ],
        previousManifestPaths: {'notes/vecchia.md', 'notes/giovane.md'},
      );
      expect(p.postManifestFileDeletions.single.path, 'notes/vecchia.md');
      expect(
        p.postManifestFileDeletions.single.reason,
        WebDavFileDeletionReason.knownOrphanGraceExpired,
      );
      final orphans = {for (final o in p.orphanFilesToReport) o.path: o.known};
      expect(orphans['notes/sconosciuta.md'], isFalse);
      expect(orphans['notes/giovane.md'], isTrue);
      expect(orphans['altro.txt'], isFalse);
      expect(hasWarning(p, WebDavWarningCode.orphanFileReported), isTrue);
    });

    test('nessuna pulizia nel giro di creazione/ricostruzione manifest', () {
      final p = plan(
        files: [
          const WebDavRemoteFile(
            path: 'notes/vecchia.md',
            sizeBytes: 10,
            mtimeMillis: now - 60 * day,
          ),
        ],
        previousManifestPaths: {'notes/vecchia.md'},
        manifestCreatedOrRebuilt: true,
      );
      expect(p.postManifestFileDeletions, isEmpty);
      expect(p.orphanFilesToReport.single.known, isTrue);
    });

    test('temporanei: proprio e vecchio cancellati, giovane segnalato', () {
      final p = plan(
        files: [
          const WebDavRemoteFile(
            path: 'notes/n1.md.scripta-tmp-aaa',
            mtimeMillis: now,
            isOwnTemp: true,
          ),
          const WebDavRemoteFile(
            path: 'notes/n2.md.scripta-tmp-bbb',
            mtimeMillis: now - 25 * hour,
          ),
          const WebDavRemoteFile(
            path: 'notes/n3.md.scripta-tmp-ccc',
            mtimeMillis: now - hour,
          ),
        ],
      );
      expect(
        p.tempFileDeletions.map((d) => d.path),
        containsAll([
          'notes/n1.md.scripta-tmp-aaa',
          'notes/n2.md.scripta-tmp-bbb',
        ]),
      );
      expect(p.orphanFilesToReport.single.path, 'notes/n3.md.scripta-tmp-ccc');
    });

    test('clock skew futuro oltre 24h segnalato, entro no', () {
      final skewed = plan(
        remoteNotes: [
          rn('n1', updatedAt: now + 25 * hour, cua: now + 25 * hour),
        ],
        files: [noteFile('n1')],
      );
      expect(hasWarning(skewed, WebDavWarningCode.clockSkewFuture), isTrue);
      expect(skewed.maxRemoteTimestampSeen, now + 25 * hour);

      final ok = plan(
        remoteNotes: [
          rn('n1', updatedAt: now + 23 * hour, cua: now + 23 * hour),
        ],
        files: [noteFile('n1')],
      );
      expect(hasWarning(ok, WebDavWarningCode.clockSkewFuture), isFalse);
    });
  });

  group('ordering', () {
    WebDavOrderingSnapshot ord(
      int version,
      String hash, {
      int updatedAt = t0,
      String device = 'dev-a',
    }) => WebDavOrderingSnapshot(
      version: version,
      updatedAt: updatedAt,
      deviceId: device,
      data: const {},
      dataHash: hash,
    );

    test('solo remoto cambiato: applica remoto', () {
      final p = plan(
        localOrdering: ord(1, 'base'),
        remoteOrdering: ord(2, 'remoto', updatedAt: t0 + hour),
        base: baseWith(ordering: ord(1, 'base')),
      );
      expect(p.orderingDecision.kind, WebDavOrderingDecisionKind.applyRemote);
      expect(p.orderingDecision.snapshot!.version, 2);
      expect(p.manifestWriteNeeded, isFalse);
    });

    test('solo locale cambiato: upload con versione incrementata', () {
      final p = plan(
        localOrdering: ord(2, 'locale', updatedAt: t0 + hour),
        remoteOrdering: ord(1, 'base'),
        base: baseWith(ordering: ord(1, 'base')),
      );
      expect(p.orderingDecision.kind, WebDavOrderingDecisionKind.uploadLocal);
      expect(p.orderingDecision.snapshot!.version, 3);
      expect(p.resultingManifest.ordering!.dataHash, 'locale');
      expect(p.manifestWriteNeeded, isTrue);
      expect(p.nextBaseState.ordering!.version, 3);
    });

    test('entrambi divergenti: versione maggiore vince', () {
      final p = plan(
        localOrdering: ord(5, 'locale', updatedAt: t0 + hour),
        remoteOrdering: ord(3, 'remoto', updatedAt: t0 + 2 * hour),
        base: baseWith(ordering: ord(1, 'base')),
      );
      expect(p.orderingDecision.kind, WebDavOrderingDecisionKind.uploadLocal);
      expect(p.orderingDecision.snapshot!.version, 6);
      expect(hasWarning(p, WebDavWarningCode.orderingConflict), isTrue);
    });

    test('entrambi divergenti pari versione: updatedAt decide', () {
      final p = plan(
        localOrdering: ord(2, 'locale', updatedAt: t0 + hour),
        remoteOrdering: ord(2, 'remoto', updatedAt: t0 + 2 * hour),
        base: baseWith(ordering: ord(1, 'base')),
      );
      expect(p.orderingDecision.kind, WebDavOrderingDecisionKind.applyRemote);
    });

    test('syncOrdering spento: blob altrui intatto', () {
      final p = plan(
        localOrdering: ord(9, 'locale', updatedAt: t0 + hour),
        remoteOrdering: ord(2, 'remoto'),
        base: baseWith(ordering: ord(1, 'base')),
        syncOrdering: false,
      );
      expect(p.orderingDecision.kind, WebDavOrderingDecisionKind.disabled);
      expect(p.resultingManifest.ordering!.dataHash, 'remoto');
      expect(p.manifestWriteNeeded, isFalse);
      expect(p.nextBaseState.ordering!.dataHash, 'base');
    });

    test('primo upload ordering senza remoto', () {
      final p = plan(localOrdering: ord(0, 'locale'));
      expect(p.orderingDecision.kind, WebDavOrderingDecisionKind.uploadLocal);
      expect(p.orderingDecision.snapshot!.version, 1);
    });
  });

  group('allegati', () {
    test('remoto nuovo: download blob + apply', () {
      final p = plan(remoteAttachments: [ra('a1')], files: [attFile('a1')]);
      expect(p.downloads.single.reason, WebDavDownloadReason.remoteAttachment);
      expect(p.applyAttachments.single.blobMissing, isFalse);
    });

    test('locale nuovo: upload blob, path deciso dall integratore', () {
      final p = plan(localAttachments: [la('a1', dirty: true)]);
      expect(p.uploads.single.kind, WebDavMergeEntityKind.attachment);
      expect(p.uploads.single.path, isNull);
      expect(p.resultingManifest.attachments.single.dto.id, 'a1');
      expect(p.markCleanAfterSuccess.attachmentIds, ['a1']);
    });

    test('locale senza blob: pending fuori manifest, resto non bloccato', () {
      final p = plan(
        localAttachments: [la('a1', dirty: true, hasLocalBlob: false)],
        localNotes: [ln('n1', dirty: true)],
      );
      expect(p.resultingManifest.attachments, isEmpty);
      expect(p.uploads.map((u) => u.entityId), ['n1']);
      expect(p.markCleanAfterSuccess.attachmentIds, isEmpty);
      expect(hasWarning(p, WebDavWarningCode.attachmentPendingBlob), isTrue);
    });

    test('remoto senza file: placeholder blobMissing', () {
      final p = plan(remoteAttachments: [ra('a1')], files: const []);
      expect(p.applyAttachments.single.blobMissing, isTrue);
      expect(p.downloads, isEmpty);
      expect(
        hasWarning(p, WebDavWarningCode.missingRemoteAttachmentFile),
        isTrue,
      );
    });

    test('pin locale vs cambio blob remoto: entrambi sopravvivono', () {
      final p = plan(
        localAttachments: [
          la('a1', isPinned: true, dirty: true, updatedAt: t0 + hour),
        ],
        remoteAttachments: [ra('a1', sha: 'sha-b', updatedAt: t0 + 2 * hour)],
        base: baseWith(attachments: {'a1': baseAtt('a1')}),
        files: [attFile('a1')],
      );
      expect(p.applyAttachments.single.dto.sha256, 'sha-b');
      expect(p.applyAttachments.single.dto.isPinned, isTrue);
      expect(p.resultingManifest.attachments.single.dto.isPinned, isTrue);
      expect(p.attachmentConflictCopies, isEmpty);
      expect(p.conflictCopies, isEmpty);
    });

    test('size blob incoerente: verifica richiesta, mai sovrascritto', () {
      final p = plan(
        localAttachments: [la('a1')],
        remoteAttachments: [ra('a1')],
        base: baseWith(attachments: {'a1': baseAtt('a1')}),
        files: [attFile('a1', size: 999)],
      );
      expect(
        hasWarning(p, WebDavWarningCode.externalAttachmentModifiedSuspected),
        isTrue,
      );
      expect(p.requiresExternalVerification, isTrue);
      expect(p.canExecute, isFalse);
      expect(
        p.downloads.single.reason,
        WebDavDownloadReason.externalVerification,
      );
      expect(p.uploads, isEmpty);
    });
  });

  group('cartelle merge', () {
    test('rinomina remota applicata, locale dirty propagata', () {
      final remoteWin = plan(
        localFolders: [lf('f1')],
        remoteFolders: [rf('f1', name: 'Nuovo', updatedAt: t0 + hour)],
        base: baseWith(folders: {'f1': baseFolder('f1')}),
      );
      expect(remoteWin.applyFolders.single.name, 'Nuovo');
      expect(remoteWin.manifestWriteNeeded, isFalse);

      final localWin = plan(
        localFolders: [
          lf('f1', name: 'Locale', dirty: true, updatedAt: t0 + hour),
        ],
        remoteFolders: [rf('f1')],
        base: baseWith(folders: {'f1': baseFolder('f1')}),
      );
      expect(localWin.resultingManifest.folders.single.dto.name, 'Locale');
      expect(localWin.manifestWriteNeeded, isTrue);
      expect(localWin.markCleanAfterSuccess.folderIds, ['f1']);
    });

    test('delete cartella vs rinomina più recente: cartella sopravvive', () {
      final p = plan(
        localFolders: [
          lf('f1', name: 'Rinominata', dirty: true, updatedAt: t0 + 2 * hour),
        ],
        remoteFolders: [rf('f1', updatedAt: t0 + hour, deletedAt: t0 + hour)],
        base: baseWith(folders: {'f1': baseFolder('f1')}),
      );
      expect(p.resultingManifest.folders.single.dto.deletedAt, isNull);
      expect(hasWarning(p, WebDavWarningCode.deleteVsEdit), isTrue);
    });
  });

  group('robustezza e determinismo', () {
    test('duplicati e id vuoti: warning, vince updatedAt maggiore', () {
      final p = plan(
        localNotes: [
          ln('n1', title: 'Vecchia', dirty: true, updatedAt: t0),
          ln('n1', title: 'Nuova', dirty: true, updatedAt: t0 + hour),
          ln('', dirty: true),
        ],
      );
      expect(p.resultingManifest.notes.single.dto.title, 'Nuova');
      expect(hasWarning(p, WebDavWarningCode.duplicateEntityId), isTrue);
      expect(hasWarning(p, WebDavWarningCode.invalidEntityId), isTrue);
    });

    test('ordine input irrilevante: piano identico', () {
      WebDavMergePlan build(bool reversed) {
        final locals = [
          ln('a', dirty: true),
          ln('b', content: 'locale', dirty: true, updatedAt: t0 + hour),
          ln('c'),
        ];
        final remotes = [
          rn('b', hash: 'h-remoto', updatedAt: t0 + 2 * hour, size: 6),
          rn('c', updatedAt: t0 + hour, deletedAt: t0 + hour),
          rn('d'),
        ];
        final files = [noteFile('b', size: 6), noteFile('c'), noteFile('d')];
        return plan(
          localNotes: reversed ? locals.reversed.toList() : locals,
          remoteNotes: reversed ? remotes.reversed.toList() : remotes,
          base: baseWith(notes: {'b': baseNote('b'), 'c': baseNote('c')}),
          files: reversed ? files.reversed.toList() : files,
        );
      }

      String signature(WebDavMergePlan p) => [
        p.downloads.map((d) => '${d.entityId}:${d.reason.name}').join(','),
        p.uploads.map((u) => u.entityId).join(','),
        p.applyNotes.map((a) => a.dto.id).join(','),
        p.conflictCopies
            .map((c) => '${c.noteId}:${c.loserSide.name}')
            .join(','),
        p.warnings.map((w) => '${w.code.name}:${w.entityId}').join(','),
        p.resultingManifest.notes.map((n) => n.dto.id).join(','),
      ].join('|');
      expect(signature(build(true)), signature(build(false)));
    });

    test('idempotenza: giro dopo apply remoto è no-op', () {
      final first = plan(
        remoteNotes: [rn('n1', hash: 'h-nuovo', updatedAt: t0 + hour)],
        files: [noteFile('n1', etag: 'e2')],
      );
      final second = planWebDavMerge(
        WebDavMergeInput(
          localNotes: [
            ln('n1', content: 'nuovo', hash: 'h-nuovo', updatedAt: t0 + hour),
          ],
          remoteManifest: first.resultingManifest,
          base: first.nextBaseState,
          remoteFiles: [noteFile('n1', etag: 'e2')],
          nowMillis: now,
        ),
      );
      expect(second.isNoOp, isTrue);
    });

    test('scala: 1000 note miste senza esplosione quadratica', () {
      final locals = <WebDavLocalNote>[];
      final remotes = <WebDavRemoteNote>[];
      final baseNotes = <String, WebDavBaseNote>{};
      final files = <WebDavRemoteFile>[];
      for (var i = 0; i < 1000; i++) {
        baseNotes['n$i'] = baseNote('n$i');
        files.add(noteFile('n$i'));
        if (i % 3 == 0) {
          locals.add(
            ln('n$i', content: 'edit-$i', dirty: true, updatedAt: t0 + hour),
          );
          remotes.add(rn('n$i'));
        } else if (i % 3 == 1) {
          locals.add(ln('n$i'));
          remotes.add(rn('n$i', hash: 'h-remoto-$i', updatedAt: t0 + hour));
        } else {
          locals.add(ln('n$i'));
          remotes.add(rn('n$i'));
        }
      }
      final sw = Stopwatch()..start();
      final p = plan(
        localNotes: locals,
        remoteNotes: remotes,
        base: baseWith(notes: baseNotes),
        files: files,
      );
      sw.stop();
      expect(p.uploads.length, 334);
      expect(p.downloads.length, 333);
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });
  });

  group('regressioni review', () {
    test('pin solo metadati: manifest scritto, nessun upload contenuto', () {
      final p = plan(
        localNotes: [
          ln('n1', isPinned: true, dirty: true, updatedAt: t0 + hour),
        ],
        remoteNotes: [rn('n1')],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
      );
      expect(p.uploads, isEmpty);
      expect(p.downloads, isEmpty);
      expect(p.manifestWriteNeeded, isTrue);
      expect(p.resultingManifest.notes.single.dto.isPinned, isTrue);
      expect(p.markCleanAfterSuccess.noteIds, ['n1']);
    });

    test('ordering da applicare non è no-op', () {
      final p = plan(
        remoteOrdering: const WebDavOrderingSnapshot(
          version: 2,
          updatedAt: t0,
          deviceId: 'dev-b',
          data: {},
          dataHash: 'remoto',
        ),
      );
      expect(p.orderingDecision.kind, WebDavOrderingDecisionKind.applyRemote);
      expect(p.isNoOp, isFalse);
    });

    test('blob allegato pending esistente mai orfano cancellabile', () {
      final p = plan(
        localAttachments: [
          la(
            'a1',
            sha: 'sha-nuova',
            dirty: true,
            hasLocalBlob: false,
            updatedAt: t0 + hour,
          ),
        ],
        remoteAttachments: [ra('a1')],
        base: baseWith(attachments: {'a1': baseAtt('a1')}),
        files: [attFile('a1', mtime: now - 60 * day)],
        previousManifestPaths: {'attachments/a1.pdf'},
      );
      expect(p.postManifestFileDeletions, isEmpty);
      expect(p.orphanFilesToReport, isEmpty);
      expect(hasWarning(p, WebDavWarningCode.attachmentPendingBlob), isTrue);
      // Manifest conserva la voce remota precedente.
      expect(p.resultingManifest.attachments.single.dto.sha256, 'sha-a');
    });

    test('cascata remota di massa conta nella guardia', () {
      final locals = [for (var i = 0; i < 20; i++) ln('n$i', folderId: 'f1')];
      final remotes = [for (var i = 0; i < 20; i++) rn('n$i', folderId: 'f1')];
      final p = plan(
        localFolders: [lf('f1')],
        localNotes: locals,
        remoteFolders: [
          rf(
            'f1',
            updatedAt: t0 + hour,
            deletedAt: t0 + hour,
            descNotes: [for (var i = 0; i < 20; i++) 'n$i'],
          ),
        ],
        remoteNotes: remotes,
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          notes: {
            for (var i = 0; i < 20; i++) 'n$i': baseNote('n$i', folderId: 'f1'),
          },
        ),
        files: [for (var i = 0; i < 20; i++) noteFile('n$i')],
      );
      expect(p.massDeletionGuard.notesToDelete, 20);
      expect(p.massDeletionGuard.triggered, isTrue);
      expect(p.canExecute, isFalse);
    });

    test('allegato apparso dopo in cartella cancellata salvato in radice', () {
      final p = plan(
        localFolders: [lf('f1')],
        remoteFolders: [rf('f1', updatedAt: t0 + hour, deletedAt: t0 + hour)],
        remoteAttachments: [ra('a1', folderId: 'f1', updatedAt: t0 + 2 * hour)],
        base: baseWith(folders: {'f1': baseFolder('f1')}),
        files: [attFile('a1')],
      );
      expect(p.rescuedToRoot.single.entityId, 'a1');
      expect(p.applyAttachments.single.dto.folderId, isNull);
      expect(p.resultingManifest.attachments.single.dto.folderId, isNull);
    });

    test(
      'descendant_ids non classificati: risolti per lookup, ignoti filtrati',
      () {
        final p = plan(
          localFolders: [lf('f1')],
          localNotes: [ln('n1', folderId: 'f1')],
          remoteFolders: [
            WebDavRemoteFolder(
              dto: folderDto('f1', updatedAt: t0 + hour, deletedAt: t0 + hour),
              descendantIds: const ['n1', 'ignoto-123'],
            ),
          ],
          remoteNotes: [rn('n1', folderId: 'f1')],
          base: baseWith(
            folders: {'f1': baseFolder('f1')},
            notes: {'n1': baseNote('n1', folderId: 'f1')},
          ),
          files: [noteFile('n1')],
        );
        expect(p.forcedCascadeTombstones.single.entityId, 'n1');
        expect(p.applyNotes.single.dto.deletedAt, t0 + hour);
        final folder = p.resultingManifest.folders.single;
        expect(folder.descendantNoteIds, ['n1']);
        expect(folder.descendantIds, isEmpty);
        // Nessuna entità finta per l'id ignoto.
        expect(
          p.resultingManifest.notes.map((n) => n.dto.id),
          isNot(contains('ignoto-123')),
        );
      },
    );
  });
  group('regressioni review 2', () {
    test(
      'P0 cascata: tombstone cartella locale, 20 pulite contano guardia',
      () {
        final ids = [for (var i = 0; i < 20; i++) 'n$i'];
        final p = plan(
          localFolders: [
            lf(
              'f1',
              dirty: true,
              updatedAt: t0 + hour,
              deletedAt: t0 + hour,
              descNotes: ids,
            ),
          ],
          localNotes: [for (final id in ids) ln(id, folderId: 'f1')],
          remoteFolders: [rf('f1')],
          remoteNotes: [for (final id in ids) rn(id, folderId: 'f1')],
          base: baseWith(
            folders: {'f1': baseFolder('f1')},
            notes: {for (final id in ids) id: baseNote(id, folderId: 'f1')},
          ),
          files: [for (final id in ids) noteFile(id)],
        );
        expect(p.forcedCascadeTombstones.length, 20);
        expect(p.massDeletionGuard.notesToDelete, 20);
        expect(p.massDeletionGuard.triggered, isTrue);
        expect(p.canExecute, isFalse);
      },
    );

    test('P1 esterno nota anche a manifest cambiato: verifica e ri-plan', () {
      final base = baseWith(
        notes: {'n1': baseNote('n1')},
        files: {
          'notes/n1.md': const WebDavRemoteFileFingerprint(
            etag: 'e1',
            sizeBytes: 5,
            mtimeMillis: t0,
          ),
        },
      );
      final suspected = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1', hash: 'h-nuovo', updatedAt: t0 + hour)],
        base: base,
        files: [noteFile('n1', etag: 'e2', mtime: t0 + hour)],
      );
      expect(suspected.requiresExternalVerification, isTrue);
      expect(suspected.uploads, isEmpty);
      expect(
        suspected.downloads.single.reason,
        WebDavDownloadReason.externalVerification,
      );

      final legit = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1', hash: 'h-nuovo', updatedAt: t0 + hour)],
        base: base,
        files: [noteFile('n1', etag: 'e2', mtime: t0 + hour)],
        verifiedExternal: {'n1': 'h-nuovo'},
      );
      expect(legit.canExecute, isTrue);
      expect(legit.applyNotes.single.contentHash, 'h-nuovo');
      expect(
        legit.applyNotes.single.contentSource,
        WebDavContentSource.remoteManifest,
      );

      final external = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1', hash: 'h-nuovo', updatedAt: t0 + hour)],
        base: base,
        files: [noteFile('n1', etag: 'e2', size: 9, mtime: t0 + 2 * hour)],
        verifiedExternal: {'n1': 'h-esterno'},
      );
      expect(
        external.applyNotes.single.contentSource,
        WebDavContentSource.externalFile,
      );
      expect(external.resultingManifest.notes.single.sha256, 'h-esterno');
      expect(external.resultingManifest.notes.single.sizeBytes, 9);
    });

    test(
      'P1 esterno allegato a manifest cambiato: verifica, niente overwrite',
      () {
        final base = baseWith(
          attachments: {'a1': baseAtt('a1')},
          files: {
            'attachments/a1.pdf': const WebDavRemoteFileFingerprint(
              etag: 'e1',
              sizeBytes: 100,
              mtimeMillis: t0,
            ),
          },
        );
        final suspected = plan(
          localAttachments: [
            la('a1', sha: 'sha-locale', dirty: true, updatedAt: t0 + 2 * hour),
          ],
          remoteAttachments: [ra('a1', sha: 'sha-b', updatedAt: t0 + hour)],
          base: base,
          files: [attFile('a1', etag: 'e2', mtime: t0 + hour)],
        );
        expect(suspected.requiresExternalVerification, isTrue);
        expect(suspected.uploads, isEmpty);
        expect(
          suspected.downloads.single.reason,
          WebDavDownloadReason.externalVerification,
        );

        final externalWins = plan(
          localAttachments: [la('a1')],
          remoteAttachments: [ra('a1', sha: 'sha-b', updatedAt: t0 + hour)],
          base: base,
          files: [attFile('a1', etag: 'e2', size: 120, mtime: t0 + 2 * hour)],
          verifiedExternal: {'a1': 'sha-esterna'},
          verifiedSizes: {'a1': 120},
        );
        expect(externalWins.applyAttachments.single.dto.sha256, 'sha-esterna');
        expect(externalWins.applyAttachments.single.dto.sizeBytes, 120);
        expect(
          externalWins.resultingManifest.attachments.single.dto.sha256,
          'sha-esterna',
        );
        expect(externalWins.uploads, isEmpty);
      },
    );

    test('P1 conflitto sha allegato: perdente preservato in copia', () {
      final localWins = plan(
        localAttachments: [
          la('a1', sha: 'sha-locale', dirty: true, updatedAt: t0 + 2 * hour),
        ],
        remoteAttachments: [ra('a1', sha: 'sha-remota', updatedAt: t0 + hour)],
        base: baseWith(attachments: {'a1': baseAtt('a1')}),
        files: [attFile('a1')],
      );
      expect(
        localWins.attachmentConflictCopies.single.loserSide,
        WebDavSide.remote,
      );
      expect(localWins.attachmentConflictCopies.single.sha256, 'sha-remota');
      expect(
        localWins.downloads.single.reason,
        WebDavDownloadReason.remoteConflictCopy,
      );
      expect(localWins.uploads.single.sha256, 'sha-locale');
      expect(
        hasWarning(localWins, WebDavWarningCode.attachmentBlobConflict),
        isTrue,
      );

      final remoteWins = plan(
        localAttachments: [
          la('a1', sha: 'sha-locale', dirty: true, updatedAt: t0 + hour),
        ],
        remoteAttachments: [
          ra('a1', sha: 'sha-remota', updatedAt: t0 + 2 * hour),
        ],
        base: baseWith(attachments: {'a1': baseAtt('a1')}),
        files: [attFile('a1')],
      );
      expect(
        remoteWins.attachmentConflictCopies.single.loserSide,
        WebDavSide.local,
      );
      expect(remoteWins.applyAttachments.single.dto.sha256, 'sha-remota');
    });

    test('P1 manifest risultante supera encode del validatore vero', () {
      const folderId = '11111111-1111-4111-8111-111111111111';
      const noteId = '22222222-2222-4222-8222-222222222222';
      const attId = '33333333-3333-4333-8333-333333333333';
      const danglingFolder = '99999999-9999-4999-8999-999999999999';
      const unknownDesc = '88888888-8888-4888-8888-888888888888';
      final sha = 'a' * 64;
      final p = plan(
        localFolders: [
          WebDavLocalFolder(
            dto: folderDto(
              folderId,
              updatedAt: t0 + hour,
              deletedAt: t0 + hour,
            ),
            dirty: true,
            descendantIds: [folderId, unknownDesc, noteId],
          ),
        ],
        localNotes: [
          WebDavLocalNote(
            dto: noteDto(noteId, folderId: folderId, updatedAt: t0),
            dirty: false,
            contentHash: sha,
            contentUpdatedAt: t0,
            contentSizeBytes: 5,
          ),
          WebDavLocalNote(
            dto: noteDto(
              '55555555-5555-4555-8555-555555555555',
              folderId: danglingFolder,
              createdAt: t0 + hour,
              updatedAt: t0 + hour,
              deletedAt: t0,
            ),
            dirty: true,
            contentHash: sha,
            contentUpdatedAt: t0,
            contentSizeBytes: 5,
          ),
        ],
        localAttachments: [
          WebDavLocalAttachment(
            dto: AttachmentChangeDto(
              id: attId,
              name: 'a/b.pdf',
              folderId: danglingFolder,
              kind: 'pdf',
              mime: 'application/pdf',
              sizeBytes: 100,
              sha256: sha,
              isFavorite: false,
              isPinned: false,
              createdAt: t0 + hour,
              updatedAt: t0 + hour,
              deletedAt: t0,
            ),
            dirty: true,
            hasLocalBlob: true,
          ),
        ],
        remoteFolders: [rf(folderId)],
        remoteNotes: [
          WebDavRemoteNote(
            dto: noteDto(noteId, folderId: folderId),
            contentUpdatedAt: t0,
            sha256: sha,
            sizeBytes: 5,
          ),
        ],
        files: [noteFile(noteId)],
      );
      final result = p.resultingManifest;
      final manifest = WebDavManifest(
        vaultId: '00000000-0000-4000-8000-000000000000',
        generation: result.generation,
        prevManifestSha256: result.generation == 1 ? null : 'b' * 64,
        generatedAt: result.generatedAt,
        folders: [
          for (final f in result.folders)
            WebDavManifestFolder(
              folder: f.dto,
              descendantIds: [
                ...f.descendantFolderIds,
                ...f.descendantNoteIds,
                ...f.descendantAttachmentIds,
                ...f.descendantIds,
              ],
            ),
        ],
        notes: [
          for (final n in result.notes)
            WebDavManifestNote(
              note: n.dto,
              contentUpdatedAt: n.contentUpdatedAt,
              sha256: n.sha256,
              size: n.sizeBytes,
            ),
        ],
        attachments: [for (final a in result.attachments) a.dto],
      );
      final decoded = WebDavManifest.decode(manifest.encode());
      expect(decoded.folders.single.descendantIds, [noteId]);
      final danglingNote = decoded.notes.firstWhere(
        (n) => n.note.id.startsWith('5555'),
      );
      expect(danglingNote.note.folderId, isNull);
      expect(
        danglingNote.note.deletedAt! >= danglingNote.note.createdAt,
        isTrue,
      );
      expect(decoded.attachments.single.folderId, isNull);
      expect(decoded.attachments.single.name, 'a-b.pdf');
    });

    test('P1 scala discendenti non classificati 5000', () {
      final ids = [for (var i = 0; i < 5000; i++) 'n$i'];
      final sw = Stopwatch()..start();
      final p = plan(
        localFolders: [lf('f1')],
        localNotes: [for (final id in ids) ln(id, folderId: 'f1')],
        remoteFolders: [
          WebDavRemoteFolder(
            dto: folderDto('f1', updatedAt: t0 + hour, deletedAt: t0 + hour),
            descendantIds: ids,
          ),
        ],
        remoteNotes: [for (final id in ids) rn(id, folderId: 'f1')],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          notes: {for (final id in ids) id: baseNote(id, folderId: 'f1')},
        ),
        files: [for (final id in ids) noteFile(id)],
      );
      sw.stop();
      expect(p.forcedCascadeTombstones.length, 5000);
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('P2 guardia libreria piccola azzerata 3/3, non 2/2', () {
      WebDavMergePlan build(int n) => plan(
        localNotes: [for (var i = 0; i < n; i++) ln('n$i')],
        remoteNotes: [
          for (var i = 0; i < n; i++)
            rn('n$i', updatedAt: t0 + hour, deletedAt: t0 + hour),
        ],
        base: baseWith(
          notes: {for (var i = 0; i < n; i++) 'n$i': baseNote('n$i')},
        ),
        files: [for (var i = 0; i < n; i++) noteFile('n$i')],
      );
      expect(build(3).massDeletionGuard.triggered, isTrue);
      expect(build(2).massDeletionGuard.triggered, isFalse);
    });

    test('P2 esterno tombstone fingerprint: segnala, non cancella', () {
      final p = plan(
        remoteNotes: [rn('n1', updatedAt: t0 + hour, deletedAt: t0 + hour)],
        remoteAttachments: [
          ra('a1', updatedAt: t0 + hour, deletedAt: t0 + hour),
        ],
        base: baseWith(
          files: {
            'notes/n1.md': const WebDavRemoteFileFingerprint(
              etag: 'e1',
              sizeBytes: 5,
              mtimeMillis: t0,
            ),
            'attachments/a1.pdf': const WebDavRemoteFileFingerprint(
              etag: 'e1',
              sizeBytes: 100,
              mtimeMillis: t0,
            ),
          },
        ),
        files: [
          noteFile('n1', etag: 'e2', mtime: t0 + hour),
          attFile('a1', etag: 'e2', mtime: t0 + hour),
        ],
      );
      expect(p.postManifestFileDeletions, isEmpty);
      expect(
        p.orphanFilesToReport.map((o) => o.path),
        containsAll(['notes/n1.md', 'attachments/a1.pdf']),
      );
      expect(
        hasWarning(p, WebDavWarningCode.externalNoteModifiedSuspected),
        isTrue,
      );
      expect(
        hasWarning(p, WebDavWarningCode.externalAttachmentModifiedSuspected),
        isTrue,
      );
    });

    test('P2 copia impossibile dichiarata e blocco entita', () {
      final p = plan(
        localNotes: [
          ln('n1', content: 'locale', dirty: true, updatedAt: t0 + 2 * hour),
        ],
        remoteNotes: [
          rn('n1', hash: 'h-remoto', updatedAt: t0 + hour, size: 6),
        ],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: const [],
      );
      expect(p.conflictCopies.single.contentAvailable, isFalse);
      expect(p.blockedNoteIds, ['n1']);
      expect(p.uploads, isEmpty);
      expect(p.resultingManifest.notes.single.sha256, 'h-remoto');
      expect(p.isNoOp, isFalse);
      expect(hasWarning(p, WebDavWarningCode.conflictCopyUnavailable), isTrue);
    });

    test('P2 allegato cascata blob dirty preservato in radice', () {
      final p = plan(
        localFolders: [lf('f1')],
        localAttachments: [
          la(
            'a1',
            folderId: 'f1',
            sha: 'sha-nuova',
            dirty: true,
            updatedAt: t0 + hour,
          ),
        ],
        remoteFolders: [
          rf(
            'f1',
            updatedAt: t0 + hour,
            deletedAt: t0 + hour,
            descAttachments: ['a1'],
          ),
        ],
        remoteAttachments: [ra('a1', folderId: 'f1')],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          attachments: {'a1': baseAtt('a1', folderId: 'f1')},
        ),
        files: [attFile('a1')],
      );
      expect(p.attachmentConflictCopies.single.loserSide, WebDavSide.local);
      expect(p.attachmentConflictCopies.single.folderId, isNull);
      expect(p.attachmentConflictCopies.single.sha256, 'sha-nuova');
      expect(p.applyAttachments.single.dto.deletedAt, isNotNull);
    });

    test('P2 ordering parita totale decide dataHash', () {
      WebDavOrderingSnapshot ord(String hash) => WebDavOrderingSnapshot(
        version: 2,
        updatedAt: t0 + hour,
        deviceId: 'dev-a',
        data: const {},
        dataHash: hash,
      );
      final localWins = plan(
        localOrdering: ord('bbb'),
        remoteOrdering: ord('aaa'),
        base: baseWith(
          ordering: const WebDavOrderingSnapshot(
            version: 1,
            updatedAt: t0,
            deviceId: 'dev-a',
            data: {},
            dataHash: 'base',
          ),
        ),
      );
      expect(
        localWins.orderingDecision.kind,
        WebDavOrderingDecisionKind.uploadLocal,
      );
      final remoteWins = plan(
        localOrdering: ord('aaa'),
        remoteOrdering: ord('bbb'),
        base: baseWith(
          ordering: const WebDavOrderingSnapshot(
            version: 1,
            updatedAt: t0,
            deviceId: 'dev-a',
            data: {},
            dataHash: 'base',
          ),
        ),
      );
      expect(
        remoteWins.orderingDecision.kind,
        WebDavOrderingDecisionKind.applyRemote,
      );
    });

    test('P2 duplicati pari timestamp deterministici a ordine invertito', () {
      String titleOf(bool reversed) {
        final notes = [
          ln('n1', title: 'Alfa', dirty: true),
          ln('n1', title: 'Beta', dirty: true),
        ];
        return plan(localNotes: reversed ? notes.reversed.toList() : notes)
            .resultingManifest
            .notes
            .single
            .dto
            .title;
      }

      expect(titleOf(true), titleOf(false));
    });

    test('P2 resurrezione da base tombstone segnalata', () {
      final p = plan(
        remoteNotes: [rn('n1', updatedAt: t0 + hour)],
        base: baseWith(notes: {'n1': baseNote('n1', deletedAt: t0)}),
        files: [noteFile('n1')],
      );
      expect(hasWarning(p, WebDavWarningCode.resurrectedFromTombstone), isTrue);
    });

    test('P2 rescue timestamp monotono oltre max remoto', () {
      final p = plan(
        localFolders: [lf('f1')],
        localNotes: [ln('n1', folderId: 'f1', dirty: true)],
        remoteFolders: [
          rf('f1', updatedAt: now + 10 * day, deletedAt: now + 10 * day),
        ],
        base: baseWith(folders: {'f1': baseFolder('f1')}),
      );
      expect(p.applyNotes.single.dto.folderId, isNull);
      expect(p.applyNotes.single.dto.updatedAt, now + 10 * day + 1);
    });

    test('P2 size esterno verificato senza size PROPFIND', () {
      final p = plan(
        localNotes: [ln('n1')],
        remoteNotes: [rn('n1')],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: const [
          WebDavRemoteFile(
            path: 'notes/n1.md',
            etag: 'e2',
            mtimeMillis: t0 + hour,
          ),
        ],
        verifiedExternal: {'n1': 'h-esterno'},
        verifiedSizes: {'n1': 42},
      );
      expect(p.resultingManifest.notes.single.sizeBytes, 42);
    });

    test('P2 path allegato mime cambiato null', () {
      final p = plan(
        localAttachments: [
          la(
            'a1',
            sha: 'sha-png',
            kind: 'image',
            mime: 'image/png',
            dirty: true,
            updatedAt: t0 + hour,
          ),
        ],
        remoteAttachments: [ra('a1')],
        base: baseWith(attachments: {'a1': baseAtt('a1')}),
        files: [attFile('a1')],
      );
      expect(p.uploads.single.path, isNull);
      expect(p.uploads.single.sha256, 'sha-png');
    });

    test('P2 temporanei manifest in radice', () {
      final p = plan(
        files: [
          const WebDavRemoteFile(path: 'manifest.json', sizeBytes: 10),
          const WebDavRemoteFile(
            path: 'manifest.json.scripta-tmp-aaa',
            mtimeMillis: now,
            isOwnTemp: true,
          ),
          const WebDavRemoteFile(
            path: 'manifest.prev.json.scripta-tmp-bbb',
            mtimeMillis: now - 25 * hour,
          ),
        ],
      );
      expect(
        p.tempFileDeletions.map((d) => d.path),
        containsAll([
          'manifest.json.scripta-tmp-aaa',
          'manifest.prev.json.scripta-tmp-bbb',
        ]),
      );
      expect(p.orphanFilesToReport, isEmpty);
    });

    test('P2 entityId incoerente col path: sconosciuto mai usato', () {
      final p = plan(
        remoteNotes: [rn('b')],
        files: const [
          WebDavRemoteFile(
            path: 'notes/a.md',
            entityId: 'b',
            entityKind: WebDavMergeEntityKind.note,
            sizeBytes: 5,
            mtimeMillis: t0,
          ),
        ],
      );
      expect(hasWarning(p, WebDavWarningCode.incoherentRemoteFile), isTrue);
      expect(p.downloads, isEmpty);
      expect(p.applyNotes, isEmpty);
      expect(p.orphanFilesToReport.single.path, 'notes/a.md');
      expect(p.orphanFilesToReport.single.known, isFalse);
    });

    test('P2 forced deletedAt mai prima di createdAt', () {
      final p = plan(
        localFolders: [lf('f1')],
        localNotes: [
          ln(
            'n1',
            folderId: 'f1',
            createdAt: t0 + 2 * hour,
            updatedAt: t0 + 2 * hour,
          ),
        ],
        remoteFolders: [
          rf(
            'f1',
            updatedAt: t0 + hour,
            deletedAt: t0 + hour,
            descNotes: ['n1'],
          ),
        ],
        remoteNotes: [rn('n1', folderId: 'f1', createdAt: t0 + 2 * hour)],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          notes: {'n1': baseNote('n1', folderId: 'f1')},
        ),
        files: [noteFile('n1')],
      );
      expect(p.applyNotes.single.dto.deletedAt, t0 + 2 * hour);
    });

    test('P2 ciclo cartelle grande spezzato una volta', () {
      const n = 2000;
      final p = plan(
        localFolders: [
          for (var i = 0; i < n; i++)
            lf('f$i', parentId: 'f${(i + 1) % n}', dirty: true),
        ],
      );
      expect(p.rescuedToRoot.length, 1);
      expect(p.rescuedToRoot.single.reason, WebDavRescueReason.folderCycle);
    });

    test('esterno allegato vs blob locale piu recente: copia esterno', () {
      final p = plan(
        localAttachments: [
          la('a1', sha: 'sha-locale', dirty: true, updatedAt: t0 + 3 * hour),
        ],
        remoteAttachments: [ra('a1', sha: 'sha-b', updatedAt: t0 + hour)],
        base: baseWith(attachments: {'a1': baseAtt('a1')}),
        files: [attFile('a1', etag: 'e2', size: 120, mtime: t0 + 2 * hour)],
        verifiedExternal: {'a1': 'sha-esterna'},
        verifiedSizes: {'a1': 120},
      );
      expect(p.attachmentConflictCopies.single.loserSide, WebDavSide.external);
      expect(p.attachmentConflictCopies.single.sha256, 'sha-esterna');
      expect(p.uploads.single.sha256, 'sha-locale');
    });

    test('copia blob impossibile: blocco allegato dichiarato', () {
      final p = plan(
        localAttachments: [
          la('a1', sha: 'sha-locale', dirty: true, updatedAt: t0 + 2 * hour),
        ],
        remoteAttachments: [ra('a1', sha: 'sha-remota', updatedAt: t0 + hour)],
        base: baseWith(attachments: {'a1': baseAtt('a1')}),
        files: const [],
      );
      expect(p.attachmentConflictCopies.single.contentAvailable, isFalse);
      expect(p.blockedAttachmentIds, ['a1']);
      expect(p.uploads, isEmpty);
      expect(p.resultingManifest.attachments.single.dto.sha256, 'sha-remota');
      expect(p.isNoOp, isFalse);
    });

    test('nome locale vs blob remoto allegato: fusi', () {
      final p = plan(
        localAttachments: [
          WebDavLocalAttachment(
            dto: attDto('a1', name: 'rinominato.pdf', updatedAt: t0 + hour),
            dirty: true,
            hasLocalBlob: true,
          ),
        ],
        remoteAttachments: [ra('a1', sha: 'sha-b', updatedAt: t0 + 2 * hour)],
        base: baseWith(attachments: {'a1': baseAtt('a1')}),
        files: [attFile('a1')],
      );
      expect(p.applyAttachments.single.dto.name, 'rinominato.pdf');
      expect(p.applyAttachments.single.dto.sha256, 'sha-b');
      expect(p.attachmentConflictCopies, isEmpty);
    });
  });
  group('regressioni review 3', () {
    String uuid(int i) =>
        '${i.toRadixString(16).padLeft(8, '0')}-0000-4000-8000-'
        '${i.toRadixString(16).padLeft(12, '0')}';

    WebDavManifest encodeResult(WebDavMergePlan p) {
      final result = p.resultingManifest;
      return WebDavManifest.decode(
        WebDavManifest(
          vaultId: uuid(0),
          generation: result.generation < 1 ? 1 : result.generation,
          prevManifestSha256: result.generation <= 1 ? null : 'b' * 64,
          generatedAt: result.generatedAt,
          folders: [
            for (final f in result.folders)
              WebDavManifestFolder(
                folder: f.dto,
                descendantIds: [
                  ...f.descendantFolderIds,
                  ...f.descendantNoteIds,
                  ...f.descendantAttachmentIds,
                  ...f.descendantIds,
                ],
              ),
          ],
          notes: [
            for (final n in result.notes)
              WebDavManifestNote(
                note: n.dto,
                contentUpdatedAt: n.contentUpdatedAt,
                sha256: n.sha256,
                size: n.sizeBytes,
              ),
          ],
          attachments: [for (final a in result.attachments) a.dto],
          ordering: result.ordering == null
              ? null
              : WebDavManifestOrdering(
                  version: result.ordering!.version,
                  updatedAt: result.ordering!.updatedAt,
                  deviceId: result.ordering!.deviceId,
                  data: result.ordering!.data,
                ),
        ).encode(),
      );
    }

    test('P1 guardia: pin-dirty cancellate remote contano, denominatore '
        'attive totali', () {
      final p = plan(
        localNotes: [
          for (var i = 0; i < 20; i++)
            ln('n$i', isPinned: i < 11, dirty: i < 11, updatedAt: t0 + hour),
        ],
        remoteNotes: [
          for (var i = 0; i < 20; i++)
            rn(
              'n$i',
              updatedAt: i < 11 ? t0 + 2 * hour : t0,
              deletedAt: i < 11 ? t0 + 2 * hour : null,
            ),
        ],
        base: baseWith(
          notes: {for (var i = 0; i < 20; i++) 'n$i': baseNote('n$i')},
        ),
        files: [for (var i = 0; i < 20; i++) noteFile('n$i')],
      );
      expect(p.massDeletionGuard.notesToDelete, 11);
      expect(p.massDeletionGuard.activeNotes, 20);
      expect(p.massDeletionGuard.triggered, isTrue);
      expect(p.canExecute, isFalse);
      // Piano provvisorio: nessuna cancellazione post-manifest elencata.
      expect(p.postManifestFileDeletions, isEmpty);

      // Denominatore: sopravvissute dirty contano anche loro (11/31).
      final diluted = plan(
        localNotes: [
          for (var i = 0; i < 31; i++)
            ln('n$i', isPinned: true, dirty: true, updatedAt: t0 + hour),
        ],
        remoteNotes: [
          for (var i = 0; i < 31; i++)
            rn(
              'n$i',
              updatedAt: i < 11 ? t0 + 2 * hour : t0,
              deletedAt: i < 11 ? t0 + 2 * hour : null,
            ),
        ],
        base: baseWith(
          notes: {for (var i = 0; i < 31; i++) 'n$i': baseNote('n$i')},
        ),
        files: [for (var i = 0; i < 31; i++) noteFile('n$i')],
      );
      expect(diluted.massDeletionGuard.notesToDelete, 11);
      expect(diluted.massDeletionGuard.activeNotes, 31);
      expect(diluted.massDeletionGuard.triggered, isFalse);
    });

    test('P1 guardia: edit-dirty in cascata remota contano', () {
      final ids = [for (var i = 0; i < 20; i++) 'n$i'];
      final p = plan(
        localFolders: [lf('f1')],
        localNotes: [
          for (final id in ids)
            ln(
              id,
              folderId: 'f1',
              content: 'edit-$id',
              dirty: true,
              updatedAt: t0 + hour,
            ),
        ],
        remoteFolders: [
          rf(
            'f1',
            updatedAt: t0 + 2 * hour,
            deletedAt: t0 + 2 * hour,
            descNotes: ids,
          ),
        ],
        remoteNotes: [for (final id in ids) rn(id, folderId: 'f1')],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          notes: {for (final id in ids) id: baseNote(id, folderId: 'f1')},
        ),
        files: [for (final id in ids) noteFile(id)],
      );
      expect(p.massDeletionGuard.notesToDelete, 20);
      expect(p.massDeletionGuard.activeNotes, 20);
      expect(p.massDeletionGuard.triggered, isTrue);
      expect(p.conflictCopies.length, 20);
    });

    test('P1 guardia: cartella locale dirty + discendenti dirty attivi '
        'contano, tombstone dirty esclusi', () {
      final ids = [for (var i = 0; i < 20; i++) 'n$i'];
      final p = plan(
        localFolders: [
          lf(
            'f1',
            dirty: true,
            updatedAt: t0 + 2 * hour,
            deletedAt: t0 + 2 * hour,
            descNotes: ids,
          ),
        ],
        localNotes: [
          for (final id in ids)
            ln(
              id,
              folderId: 'f1',
              content: 'edit-$id',
              dirty: true,
              updatedAt: t0 + hour,
            ),
        ],
        remoteFolders: [rf('f1')],
        remoteNotes: [for (final id in ids) rn(id, folderId: 'f1')],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          notes: {for (final id in ids) id: baseNote(id, folderId: 'f1')},
        ),
        files: [for (final id in ids) noteFile(id)],
      );
      // La cartella è tombstone locale dirty: esclusa. Le note attive
      // dirty forzate contano tutte.
      expect(p.massDeletionGuard.foldersToDelete, 0);
      expect(p.massDeletionGuard.notesToDelete, 20);
      expect(p.massDeletionGuard.triggered, isTrue);

      // Discendenti già tombstone locali dirty (cascata locale fatta):
      // esclusi, guardia ferma.
      final localCascade = plan(
        localFolders: [
          lf(
            'f1',
            dirty: true,
            updatedAt: t0 + hour,
            deletedAt: t0 + hour,
            descNotes: ids,
          ),
        ],
        localNotes: [
          for (final id in ids)
            ln(
              id,
              folderId: 'f1',
              dirty: true,
              updatedAt: t0 + hour,
              deletedAt: t0 + hour,
            ),
        ],
        remoteFolders: [rf('f1')],
        remoteNotes: [for (final id in ids) rn(id, folderId: 'f1')],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          notes: {for (final id in ids) id: baseNote(id, folderId: 'f1')},
        ),
        files: [for (final id in ids) noteFile(id)],
      );
      expect(localCascade.massDeletionGuard.totalToDelete, 0);
      expect(localCascade.canExecute, isTrue);
    });

    test('P1 esterno nota voce rimossa + locale dirty: verifica '
        'obbligatoria, niente overwrite', () {
      final base = baseWith(
        notes: {'n1': baseNote('n1')},
        files: {
          'notes/n1.md': const WebDavRemoteFileFingerprint(
            etag: 'e1',
            sizeBytes: 5,
            mtimeMillis: t0,
          ),
        },
      );
      final suspected = plan(
        localNotes: [
          ln('n1', content: 'locale', dirty: true, updatedAt: t0 + 3 * hour),
        ],
        base: base,
        files: [noteFile('n1', etag: 'e2', size: 9, mtime: t0 + 2 * hour)],
        generatedAt: t0 + hour,
      );
      expect(suspected.requiresExternalVerification, isTrue);
      expect(suspected.canExecute, isFalse);
      expect(suspected.uploads, isEmpty);
      expect(suspected.postManifestFileDeletions, isEmpty);
      expect(
        suspected.downloads.single.reason,
        WebDavDownloadReason.externalVerification,
      );
      expect(suspected.downloads.single.expectedSha256, 'h-testo');

      // Verificato esterno diverso: locale più recente vince, esterno
      // preservato in copia, poi upload lecito.
      final resolved = plan(
        localNotes: [
          ln('n1', content: 'locale', dirty: true, updatedAt: t0 + 3 * hour),
        ],
        base: base,
        files: [noteFile('n1', etag: 'e2', size: 9, mtime: t0 + 2 * hour)],
        generatedAt: t0 + hour,
        verifiedExternal: {'n1': 'h-esterno'},
        verifiedSizes: {'n1': 9},
      );
      expect(resolved.canExecute, isTrue);
      expect(resolved.conflictCopies.single.loserSide, WebDavSide.external);
      expect(resolved.conflictCopies.single.contentHash, 'h-esterno');
      expect(resolved.uploads.single.sha256, 'h-locale');
      expect(resolved.resultingManifest.notes.single.sha256, 'h-locale');

      // Solo pin dirty + esterno: vince esterno, pin preservato.
      final pinOnly = plan(
        localNotes: [
          ln('n1', isPinned: true, dirty: true, updatedAt: t0 + hour),
        ],
        base: base,
        files: [noteFile('n1', etag: 'e2', size: 9, mtime: t0 + 2 * hour)],
        generatedAt: t0 + hour,
        verifiedExternal: {'n1': 'h-esterno'},
        verifiedSizes: {'n1': 9},
      );
      expect(pinOnly.applyNotes.single.contentHash, 'h-esterno');
      expect(
        pinOnly.applyNotes.single.contentSource,
        WebDavContentSource.externalFile,
      );
      expect(pinOnly.applyNotes.single.dto.isPinned, isTrue);
      expect(pinOnly.uploads, isEmpty);
      expect(pinOnly.resultingManifest.notes.single.sizeBytes, 9);

      // Hash verificato = base: nessun esterno, upload locale normale.
      final legit = plan(
        localNotes: [
          ln('n1', content: 'locale', dirty: true, updatedAt: t0 + 3 * hour),
        ],
        base: base,
        files: [noteFile('n1', etag: 'e2', size: 5, mtime: t0 + 2 * hour)],
        generatedAt: t0 + hour,
        verifiedExternal: {'n1': 'h-testo'},
        verifiedSizes: {'n1': 5},
      );
      expect(legit.canExecute, isTrue);
      expect(legit.uploads.single.sha256, 'h-locale');
      expect(legit.conflictCopies, isEmpty);
    });

    test('P1 esterno allegato voce rimossa + locale dirty: verifica '
        'obbligatoria, niente overwrite', () {
      final base = baseWith(
        attachments: {'a1': baseAtt('a1')},
        files: {
          'attachments/a1.pdf': const WebDavRemoteFileFingerprint(
            etag: 'e1',
            sizeBytes: 100,
            mtimeMillis: t0,
          ),
        },
      );
      final suspected = plan(
        localAttachments: [
          la('a1', sha: 'sha-locale', dirty: true, updatedAt: t0 + 3 * hour),
        ],
        base: base,
        files: [attFile('a1', etag: 'e2', size: 120, mtime: t0 + 2 * hour)],
        generatedAt: t0 + hour,
      );
      expect(suspected.requiresExternalVerification, isTrue);
      expect(suspected.uploads, isEmpty);
      expect(suspected.postManifestFileDeletions, isEmpty);
      expect(
        suspected.downloads.single.reason,
        WebDavDownloadReason.externalVerification,
      );

      final resolved = plan(
        localAttachments: [
          la('a1', sha: 'sha-locale', dirty: true, updatedAt: t0 + 3 * hour),
        ],
        base: base,
        files: [attFile('a1', etag: 'e2', size: 120, mtime: t0 + 2 * hour)],
        generatedAt: t0 + hour,
        verifiedExternal: {'a1': 'sha-esterna'},
        verifiedSizes: {'a1': 120},
      );
      expect(resolved.canExecute, isTrue);
      expect(
        resolved.attachmentConflictCopies.single.loserSide,
        WebDavSide.external,
      );
      expect(resolved.uploads.single.sha256, 'sha-locale');

      // Solo pin dirty: blob esterno adottato, pin preservato.
      final pinOnly = plan(
        localAttachments: [
          la('a1', isPinned: true, dirty: true, updatedAt: t0 + hour),
        ],
        base: base,
        files: [attFile('a1', etag: 'e2', size: 120, mtime: t0 + 2 * hour)],
        generatedAt: t0 + hour,
        verifiedExternal: {'a1': 'sha-esterna'},
        verifiedSizes: {'a1': 120},
      );
      expect(pinOnly.applyAttachments.single.dto.sha256, 'sha-esterna');
      expect(pinOnly.applyAttachments.single.dto.sizeBytes, 120);
      expect(pinOnly.applyAttachments.single.dto.isPinned, isTrue);
      expect(pinOnly.uploads, isEmpty);
    });

    test('P1 rescue timestamp clamp al massimo valido', () {
      final p = plan(
        localFolders: [lf('f1')],
        localNotes: [ln('n1', folderId: 'f1', dirty: true)],
        remoteFolders: [
          rf(
            'f1',
            updatedAt: kWebDavMaxTimestampMillis,
            deletedAt: kWebDavMaxTimestampMillis,
          ),
        ],
        base: baseWith(folders: {'f1': baseFolder('f1')}),
        nowMillis: kWebDavMaxTimestampMillis + day,
      );
      expect(p.applyNotes.single.dto.updatedAt, kWebDavMaxTimestampMillis);
      expect(
        p.resultingManifest.generatedAt,
        lessThanOrEqualTo(kWebDavMaxTimestampMillis),
      );
    });

    test('P1 500 cartelle annidate tombstone: descendant totali entro '
        'limite, encode valido, forzatura preservata', () {
      const n = 500;
      final sha = 'a' * 64;
      final p = plan(
        localFolders: [
          for (var i = 1; i <= n; i++)
            WebDavLocalFolder(
              dto: folderDto(uuid(i), parentId: i == 1 ? null : uuid(i - 1)),
              dirty: false,
            ),
        ],
        localNotes: [
          WebDavLocalNote(
            dto: noteDto(uuid(n + 1), folderId: uuid(n)),
            dirty: false,
            contentHash: sha,
            contentUpdatedAt: t0,
            contentSizeBytes: 5,
          ),
        ],
        remoteFolders: [
          for (var i = 1; i <= n; i++)
            WebDavRemoteFolder(
              dto: folderDto(
                uuid(i),
                parentId: i == 1 ? null : uuid(i - 1),
                updatedAt: t0 + hour,
                deletedAt: t0 + hour,
              ),
              descendantFolderIds: [for (var j = i + 1; j <= n; j++) uuid(j)],
              descendantNoteIds: [uuid(n + 1)],
            ),
        ],
        remoteNotes: [
          WebDavRemoteNote(
            dto: noteDto(uuid(n + 1), folderId: uuid(n)),
            contentUpdatedAt: t0,
            sha256: sha,
            sizeBytes: 5,
          ),
        ],
        files: [noteFile(uuid(n + 1))],
        massDeletionConfirmed: true,
      );
      final totalDescendants = p.resultingManifest.folders.fold<int>(
        0,
        (sum, f) =>
            sum +
            f.descendantFolderIds.length +
            f.descendantNoteIds.length +
            f.descendantAttachmentIds.length +
            f.descendantIds.length,
      );
      expect(
        totalDescendants,
        lessThanOrEqualTo(kWebDavManifestMaxDescendants),
      );
      // Riduzione a figli diretti: ogni cartella registra al massimo la
      // figlia (la nota solo nell'ultima), la cascata chiude comunque.
      for (final f in p.resultingManifest.folders) {
        expect(f.descendantFolderIds.length, lessThanOrEqualTo(1));
      }
      expect(p.manifestWriteBlocked, isFalse);
      expect(p.canExecute, isTrue);
      expect(p.resultingManifest.notes.single.dto.deletedAt, isNotNull);
      final decoded = encodeResult(p);
      expect(decoded.folders.length, n);
      expect(decoded.notes.single.note.deletedAt, isNotNull);
    });

    test('P1 descendant oltre limite non riducibili: blocco esplicito', () {
      final ids = [for (var i = 0; i < 5; i++) 'n$i'];
      final p = plan(
        localFolders: [lf('f1')],
        localNotes: [for (final id in ids) ln(id, folderId: 'f1')],
        remoteFolders: [
          rf('f1', updatedAt: t0 + hour, deletedAt: t0 + hour, descNotes: ids),
        ],
        remoteNotes: [for (final id in ids) rn(id, folderId: 'f1')],
        base: baseWith(
          folders: {'f1': baseFolder('f1')},
          notes: {for (final id in ids) id: baseNote(id, folderId: 'f1')},
        ),
        files: [for (final id in ids) noteFile(id)],
        massDeletionConfirmed: true,
        options: const WebDavMergeOptions(manifestDescendantLimit: 3),
      );
      expect(p.manifestWriteBlocked, isTrue);
      expect(p.canExecute, isFalse);
      expect(hasWarning(p, WebDavWarningCode.manifestLimitExceeded), isTrue);
      expect(
        p.resultingManifest.folders.single.descendantNoteIds.length,
        lessThanOrEqualTo(3),
      );
      expect(p.postManifestFileDeletions, isEmpty);
    });

    test('P1 sanitize UTF-16: emoji e surrogate spaiate, encode valido', () {
      final sha = 'a' * 64;
      final p = plan(
        localFolders: [
          WebDavLocalFolder(
            dto: folderDto(uuid(1), name: '😀' * 1000, updatedAt: t0),
            dirty: true,
          ),
        ],
        localNotes: [
          WebDavLocalNote(
            dto: noteDto(
              uuid(2),
              title: '${'😀' * 6000}\uD800fine',
              folderId: uuid(1),
            ),
            dirty: true,
            contentHash: sha,
            contentUpdatedAt: t0,
            contentSizeBytes: 5,
          ),
        ],
        localAttachments: [
          WebDavLocalAttachment(
            dto: AttachmentChangeDto(
              id: uuid(3),
              name: '${'😀' * 400}.pdf',
              folderId: uuid(1),
              kind: 'pdf',
              mime: 'application/pdf',
              sizeBytes: 100,
              sha256: sha,
              isFavorite: false,
              isPinned: false,
              createdAt: t0,
              updatedAt: t0,
              deletedAt: null,
            ),
            dirty: true,
            hasLocalBlob: true,
          ),
        ],
      );
      expect(
        p.resultingManifest.folders.single.dto.name.length,
        lessThanOrEqualTo(1000),
      );
      expect(
        p.resultingManifest.notes.single.dto.title.length,
        lessThanOrEqualTo(10000),
      );
      expect(
        p.resultingManifest.attachments.single.dto.name.length,
        lessThanOrEqualTo(512),
      );
      final decoded = encodeResult(p);
      expect(decoded.folders.single.folder.name.length, 1000);
    });

    test('P1 clamp timestamp e pending/blocked size oltre max', () {
      final sha = 'a' * 64;
      final p = plan(
        localFolders: [
          WebDavLocalFolder(
            dto: folderDto(
              uuid(1),
              updatedAt: kWebDavMaxTimestampMillis + day,
              deletedAt: -5,
            ),
            dirty: true,
          ),
        ],
        localNotes: [
          WebDavLocalNote(
            dto: noteDto(
              uuid(2),
              createdAt: kWebDavMaxTimestampMillis + day,
              updatedAt: -1,
            ),
            dirty: true,
            contentHash: sha,
            contentUpdatedAt: kWebDavMaxTimestampMillis + day,
            contentSizeBytes: kWebDavNoteMaxBytes + 1,
          ),
        ],
        localAttachments: [
          WebDavLocalAttachment(
            dto: AttachmentChangeDto(
              id: uuid(3),
              name: 'big.pdf',
              folderId: null,
              kind: 'pdf',
              mime: 'application/pdf',
              sizeBytes: kWebDavAttachmentMaxBytes + 1,
              sha256: sha,
              isFavorite: false,
              isPinned: false,
              createdAt: -10,
              updatedAt: kWebDavMaxTimestampMillis + day,
              deletedAt: null,
            ),
            dirty: true,
            hasLocalBlob: true,
          ),
        ],
      );
      final folder = p.resultingManifest.folders.single.dto;
      expect(folder.updatedAt, kWebDavMaxTimestampMillis);
      expect(folder.deletedAt, 0);
      // Nota oltre tetto: bloccata e omessa, niente upload.
      expect(p.blockedNoteIds, [uuid(2)]);
      expect(p.resultingManifest.notes, isEmpty);
      expect(p.uploads.where((u) => u.entityId == uuid(2)), isEmpty);
      // Allegato oltre tetto: pending fuori manifest, niente upload.
      expect(p.pendingAttachmentIds, [uuid(3)]);
      expect(p.resultingManifest.attachments, isEmpty);
      expect(p.uploads.where((u) => u.entityId == uuid(3)), isEmpty);
      encodeResult(p);
    });

    test('P1 duplicati cross-kind: priorità cartella > nota > allegato', () {
      final p = plan(
        localFolders: [lf('x1')],
        localNotes: [ln('x1', dirty: true)],
        localAttachments: [la('x1', dirty: true)],
      );
      expect(p.resultingManifest.folders.single.dto.id, 'x1');
      expect(p.resultingManifest.notes, isEmpty);
      expect(p.resultingManifest.attachments, isEmpty);
      expect(hasWarning(p, WebDavWarningCode.duplicateEntityId), isTrue);

      final noteVsAtt = plan(
        localNotes: [ln('y1', dirty: true)],
        localAttachments: [la('y1', dirty: true)],
      );
      expect(noteVsAtt.resultingManifest.notes.single.dto.id, 'y1');
      expect(noteVsAtt.resultingManifest.attachments, isEmpty);
    });

    test('P1 overflow generation e ordering clampati', () {
      final p = plan(
        localNotes: [ln('n1', dirty: true)],
        generation: 9007199254740991,
        localOrdering: const WebDavOrderingSnapshot(
          version: 0x7fffffff,
          updatedAt: kWebDavMaxTimestampMillis + day,
          deviceId: 'dev-a',
          data: {},
          dataHash: 'locale',
        ),
      );
      expect(p.resultingManifest.generation, 9007199254740991);
      expect(p.orderingDecision.snapshot!.version, 0x7fffffff);
      expect(p.orderingDecision.snapshot!.updatedAt, kWebDavMaxTimestampMillis);
      expect(hasWarning(p, WebDavWarningCode.sanitizedForManifest), isTrue);
    });

    test('P2 size verificata scritta anche a hash coincidente', () {
      final base = baseWith(
        notes: {'n1': baseNote('n1')},
        attachments: {'a1': baseAtt('a1')},
        files: {
          'notes/n1.md': const WebDavRemoteFileFingerprint(
            etag: 'e1',
            sizeBytes: 5,
            mtimeMillis: t0,
          ),
          'attachments/a1.pdf': const WebDavRemoteFileFingerprint(
            etag: 'e1',
            sizeBytes: 100,
            mtimeMillis: t0,
          ),
        },
      );
      final p = plan(
        localNotes: [ln('n1')],
        localAttachments: [la('a1')],
        remoteNotes: [rn('n1')],
        remoteAttachments: [ra('a1')],
        base: base,
        files: [
          noteFile('n1', etag: 'e2', size: 9, mtime: t0 + hour),
          attFile('a1', etag: 'e2', size: 120, mtime: t0 + hour),
        ],
        verifiedExternal: {'n1': 'h-testo', 'a1': 'sha-a'},
        verifiedSizes: {'n1': 9, 'a1': 120},
      );
      expect(p.canExecute, isTrue);
      expect(p.resultingManifest.notes.single.sizeBytes, 9);
      expect(p.resultingManifest.attachments.single.dto.sizeBytes, 120);
      expect(p.manifestWriteNeeded, isTrue);
      expect(p.conflictCopies, isEmpty);
      expect(p.attachmentConflictCopies, isEmpty);
    });

    test('P2 piano provvisorio verifica: nessuna postManifestDeletion', () {
      final p = plan(
        localNotes: [ln('n1'), ln('n2')],
        remoteNotes: [
          rn('n1'),
          rn('n2', updatedAt: t0 + hour, deletedAt: t0 + hour),
        ],
        base: baseWith(
          notes: {'n1': baseNote('n1'), 'n2': baseNote('n2')},
          files: {
            'notes/n1.md': const WebDavRemoteFileFingerprint(
              etag: 'e1',
              sizeBytes: 5,
              mtimeMillis: t0,
            ),
          },
        ),
        files: [
          noteFile('n1', etag: 'e2', mtime: t0 + hour),
          noteFile('n2'),
        ],
      );
      expect(p.requiresExternalVerification, isTrue);
      expect(p.postManifestFileDeletions, isEmpty);
      expect(p.orphanFilesToReport.map((o) => o.path), contains('notes/n2.md'));
    });

    test('P2 cancellazioni remote-only oltre 100: decisione esplicita, '
        'guardia ferma', () {
      final p = plan(
        remoteNotes: [
          for (var i = 0; i < 101; i++)
            rn('r$i', updatedAt: t0 + hour, deletedAt: t0 + hour),
        ],
        files: [for (var i = 0; i < 101; i++) noteFile('r$i')],
      );
      expect(p.massDeletionGuard.totalToDelete, 0);
      expect(p.massDeletionGuard.triggered, isFalse);
      expect(p.canExecute, isTrue);
    });

    test('P1 guardia: assenza manifest con pin-dirty vecchie conta; '
        'edit recente risorge; ricostruito esente', () {
      final p = plan(
        localNotes: [
          for (var i = 0; i < 20; i++)
            ln('n$i', isPinned: true, dirty: true, updatedAt: t0 + hour),
        ],
        base: baseWith(
          notes: {for (var i = 0; i < 20; i++) 'n$i': baseNote('n$i')},
        ),
        files: [for (var i = 0; i < 20; i++) noteFile('n$i')],
        generatedAt: t0 + 2 * hour,
      );
      expect(p.massDeletionGuard.notesToDelete, 20);
      expect(p.massDeletionGuard.activeNotes, 20);
      expect(p.massDeletionGuard.triggered, isTrue);
      expect(p.uploads, isEmpty);

      final resurrect = plan(
        localNotes: [
          ln('n1', content: 'nuovo', dirty: true, updatedAt: t0 + 3 * hour),
        ],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
        generatedAt: t0 + 2 * hour,
      );
      expect(resurrect.resultingManifest.notes.single.dto.deletedAt, isNull);
      expect(resurrect.uploads.single.sha256, 'h-nuovo');

      final rebuilt = plan(
        localNotes: [ln('n1')],
        base: baseWith(notes: {'n1': baseNote('n1')}),
        files: [noteFile('n1')],
        generatedAt: t0 + 2 * hour,
        manifestCreatedOrRebuilt: true,
      );
      expect(rebuilt.resultingManifest.notes.single.dto.deletedAt, isNull);
      expect(rebuilt.massDeletionGuard.totalToDelete, 0);
    });

    test('P2 seeding metaFingerprint assente: fallback pin preservato', () {
      // Base vecchia senza metaFingerprint (seeding non fatto): pin
      // locale più vecchio vs blob remoto più recente. Il fallback
      // attribuisce i metadati al locale: pin e blob sopravvivono.
      final legacyBase = WebDavBaseAttachment(
        metadataFingerprint: webDavAttachmentMetadataFingerprint(attDto('a1')),
        updatedAt: t0,
        deleted: false,
        sha256: 'sha-a',
      );
      final p = plan(
        localAttachments: [
          la('a1', isPinned: true, dirty: true, updatedAt: t0 + hour),
        ],
        remoteAttachments: [ra('a1', sha: 'sha-b', updatedAt: t0 + 2 * hour)],
        base: baseWith(attachments: {'a1': legacyBase}),
        files: [attFile('a1', etag: 'e2', mtime: t0 + 2 * hour)],
      );
      expect(p.applyAttachments.single.dto.isPinned, isTrue);
      expect(p.applyAttachments.single.dto.sha256, 'sha-b');
      expect(hasWarning(p, WebDavWarningCode.metadataConflict), isFalse);
      // La base successiva è seedata correttamente.
      expect(
        p.nextBaseState.attachments['a1']!.metaFingerprint,
        webDavAttachmentMetaFingerprint(
          p.resultingManifest.attachments.single.dto,
        ),
      );
    });
  });

  group('tombstone/assenti esterni e ritenzione fingerprint', () {
    WebDavBaseState noteBase() => baseWith(
      notes: {'n1': baseNote('n1')},
      files: {
        'notes/n1.md': const WebDavRemoteFileFingerprint(
          etag: 'e1',
          sizeBytes: 5,
          mtimeMillis: t0,
        ),
      },
    );
    WebDavBaseState attBase() => baseWith(
      attachments: {'a1': baseAtt('a1')},
      files: {
        'attachments/a1.pdf': const WebDavRemoteFileFingerprint(
          etag: 'e1',
          sizeBytes: 100,
          mtimeMillis: t0,
        ),
      },
    );

    test('nota tombstone remoto + edit esterno pari dimensione: '
        'verifica, copia external, tombstone procede', () {
      final provisional = plan(
        localNotes: [ln('n1')],
        remoteNotes: [
          rn('n1', updatedAt: t0 + 2 * hour, deletedAt: t0 + 2 * hour),
        ],
        base: noteBase(),
        files: [noteFile('n1', etag: 'e2', mtime: t0 + 3 * hour)],
      );
      expect(provisional.requiresExternalVerification, isTrue);
      expect(
        provisional.downloads.single.reason,
        WebDavDownloadReason.externalVerification,
      );
      expect(provisional.downloads.single.expectedSha256, 'h-testo');
      expect(provisional.postManifestFileDeletions, isEmpty);

      final p = plan(
        localNotes: [ln('n1')],
        remoteNotes: [
          rn('n1', updatedAt: t0 + 2 * hour, deletedAt: t0 + 2 * hour),
        ],
        base: noteBase(),
        files: [noteFile('n1', etag: 'e2', mtime: t0 + 3 * hour)],
        verifiedExternal: {'n1': 'h-esterno'},
        verifiedSizes: {'n1': 5},
      );
      expect(p.requiresExternalVerification, isFalse);
      expect(p.conflictCopies.single.loserSide, WebDavSide.external);
      expect(p.conflictCopies.single.contentHash, 'h-esterno');
      expect(p.resultingManifest.notes.single.dto.deletedAt, isNotNull);
      expect(
        p.postManifestFileDeletions.map((d) => d.path),
        contains('notes/n1.md'),
      );
    });

    test('nota tombstone + hash verificato uguale al noto: '
        'cancellazione normale senza copia', () {
      final p = plan(
        localNotes: [ln('n1')],
        remoteNotes: [
          rn('n1', updatedAt: t0 + 2 * hour, deletedAt: t0 + 2 * hour),
        ],
        base: noteBase(),
        files: [noteFile('n1', etag: 'e2', mtime: t0 + 3 * hour)],
        verifiedExternal: {'n1': 'h-testo'},
        verifiedSizes: {'n1': 5},
      );
      expect(p.conflictCopies, isEmpty);
      expect(
        p.postManifestFileDeletions.map((d) => d.path),
        contains('notes/n1.md'),
      );
    });

    test('nota tombstone locale + edit esterno: tombstone vince, '
        'copia external', () {
      final p = plan(
        localNotes: [
          ln(
            'n1',
            dirty: true,
            updatedAt: t0 + 2 * hour,
            deletedAt: t0 + 2 * hour,
          ),
        ],
        remoteNotes: [rn('n1')],
        base: noteBase(),
        files: [noteFile('n1', etag: 'e2', mtime: t0 + hour)],
        verifiedExternal: {'n1': 'h-esterno'},
        verifiedSizes: {'n1': 5},
      );
      expect(p.resultingManifest.notes.single.dto.deletedAt, isNotNull);
      expect(p.conflictCopies.single.loserSide, WebDavSide.external);
      expect(p.conflictCopies.single.contentHash, 'h-esterno');
    });

    test('allegato tombstone remoto + edit esterno: copia external, '
        'tombstone procede', () {
      final provisional = plan(
        localAttachments: [la('a1')],
        remoteAttachments: [
          ra('a1', updatedAt: t0 + 2 * hour, deletedAt: t0 + 2 * hour),
        ],
        base: attBase(),
        files: [attFile('a1', etag: 'e2', mtime: t0 + 3 * hour)],
      );
      expect(provisional.requiresExternalVerification, isTrue);
      expect(provisional.downloads.single.expectedSha256, 'sha-a');

      final p = plan(
        localAttachments: [la('a1')],
        remoteAttachments: [
          ra('a1', updatedAt: t0 + 2 * hour, deletedAt: t0 + 2 * hour),
        ],
        base: attBase(),
        files: [attFile('a1', etag: 'e2', mtime: t0 + 3 * hour)],
        verifiedExternal: {'a1': 'sha-esterno'},
        verifiedSizes: {'a1': 100},
      );
      expect(p.attachmentConflictCopies.single.loserSide, WebDavSide.external);
      expect(p.attachmentConflictCopies.single.sha256, 'sha-esterno');
      expect(p.resultingManifest.attachments.single.dto.deletedAt, isNotNull);
      expect(
        p.postManifestFileDeletions.map((d) => d.path),
        contains('attachments/a1.pdf'),
      );
    });

    test('allegato tombstone locale + edit esterno: tombstone vince, '
        'copia external', () {
      final p = plan(
        localAttachments: [
          la(
            'a1',
            dirty: true,
            updatedAt: t0 + 2 * hour,
            deletedAt: t0 + 2 * hour,
          ),
        ],
        remoteAttachments: [ra('a1')],
        base: attBase(),
        files: [attFile('a1', etag: 'e2', mtime: t0 + hour)],
        verifiedExternal: {'a1': 'sha-esterno'},
        verifiedSizes: {'a1': 100},
      );
      expect(p.resultingManifest.attachments.single.dto.deletedAt, isNotNull);
      expect(p.attachmentConflictCopies.single.loserSide, WebDavSide.external);
      expect(p.attachmentConflictCopies.single.sha256, 'sha-esterno');
    });

    test('assenti dal manifest puliti + edit esterno: copia external, '
        'cancellazione implicita procede', () {
      final pn = plan(
        localNotes: [ln('n1')],
        base: noteBase(),
        generatedAt: t0 + 2 * hour,
        files: [noteFile('n1', etag: 'e2', mtime: t0 + 3 * hour)],
        verifiedExternal: {'n1': 'h-esterno'},
        verifiedSizes: {'n1': 5},
      );
      expect(pn.conflictCopies.single.contentHash, 'h-esterno');
      expect(pn.resultingManifest.notes.single.dto.deletedAt, isNotNull);
      expect(
        pn.postManifestFileDeletions.map((d) => d.path),
        contains('notes/n1.md'),
      );

      final pa = plan(
        localAttachments: [la('a1')],
        base: attBase(),
        generatedAt: t0 + 2 * hour,
        files: [attFile('a1', etag: 'e2', mtime: t0 + 3 * hour)],
        verifiedExternal: {'a1': 'sha-esterno'},
        verifiedSizes: {'a1': 100},
      );
      expect(pa.attachmentConflictCopies.single.sha256, 'sha-esterno');
      expect(pa.resultingManifest.attachments.single.dto.deletedAt, isNotNull);
      expect(
        pa.postManifestFileDeletions.map((d) => d.path),
        contains('attachments/a1.pdf'),
      );
    });

    test('protetto non copiabile pari dimensione: protezione non '
        'evapora in due giri, fingerprint precedente ritenuto', () {
      // Nessuna riga locale/remota: copia impossibile, file noto
      // vecchio oltre grazia ma protetto.
      final first = plan(
        base: noteBase(),
        files: [noteFile('n1', etag: 'e2', mtime: now - 40 * day)],
        previousManifestPaths: {'notes/n1.md'},
        verifiedExternal: {'n1': 'h-esterno'},
        verifiedSizes: {'n1': 5},
      );
      expect(first.postManifestFileDeletions, isEmpty);
      expect(first.orphanFilesToReport.single.known, isTrue);
      expect(first.nextBaseState.files['notes/n1.md']!.etag, 'e1');

      // Giro dopo con la base ritenuta: ancora sospetto, ancora
      // protetto, fingerprint ancora quello precedente.
      final second = plan(
        base: first.nextBaseState,
        files: [noteFile('n1', etag: 'e2', mtime: now - 40 * day)],
        previousManifestPaths: {'notes/n1.md'},
      );
      expect(second.requiresExternalVerification, isTrue);
      final secondVerified = plan(
        base: first.nextBaseState,
        files: [noteFile('n1', etag: 'e2', mtime: now - 40 * day)],
        previousManifestPaths: {'notes/n1.md'},
        verifiedExternal: {'n1': 'h-esterno'},
        verifiedSizes: {'n1': 5},
      );
      expect(secondVerified.postManifestFileDeletions, isEmpty);
      expect(secondVerified.nextBaseState.files['notes/n1.md']!.etag, 'e1');
    });

    test('orfano noto resta noto; sconosciuto e temp mai in base', () {
      final p = plan(
        files: [
          const WebDavRemoteFile(
            path: 'notes/giovane.md',
            etag: 'e9',
            sizeBytes: 10,
            mtimeMillis: now - day,
          ),
          const WebDavRemoteFile(
            path: 'notes/sconosciuta.md',
            etag: 'e8',
            sizeBytes: 10,
            mtimeMillis: now - day,
          ),
          const WebDavRemoteFile(
            path: 'notes/n1.md.scripta-tmp-aaa',
            etag: 'e7',
            mtimeMillis: now - hour,
          ),
        ],
        previousManifestPaths: {'notes/giovane.md'},
      );
      expect(p.nextBaseState.files.keys, contains('notes/giovane.md'));
      expect(
        p.nextBaseState.files.keys,
        isNot(contains('notes/sconosciuta.md')),
      );
      expect(
        p.nextBaseState.files.keys.where((k) => k.contains('scripta-tmp')),
        isEmpty,
      );
    });

    test('allegato bloccato: fingerprint precedente ritenuto', () {
      final p = plan(
        localAttachments: [
          la('a1', sha: 'sha-b', dirty: true, updatedAt: t0 + 2 * hour),
        ],
        remoteAttachments: [ra('a1', sha: 'sha-c', updatedAt: t0 + hour)],
        base: attBase(),
        // File remoto assente: copia del perdente impossibile.
        files: const [],
      );
      expect(p.blockedAttachmentIds, contains('a1'));
      expect(p.nextBaseState.files['attachments/a1.pdf']!.etag, 'e1');
    });
  });

  group('entità bloccata contenuto incoerente', () {
    test('nota bloccata: manifest invariato, niente upload/download, '
        'resto libero, fingerprint conservato', () {
      final p = plan(
        localNotes: [
          ln('n1', content: 'locale', dirty: true, updatedAt: t0 + hour),
          ln('n2', content: 'nuova', dirty: true),
        ],
        remoteNotes: [rn('n1')],
        base: baseWith(
          notes: {'n1': baseNote('n1')},
          files: {
            'notes/n1.md': const WebDavRemoteFileFingerprint(
              etag: 'e1',
              sizeBytes: 5,
              mtimeMillis: t0,
            ),
          },
        ),
        files: [noteFile('n1', etag: 'e2', size: 9, mtime: t0 + hour)],
        blockedNotes: {'n1'},
      );
      expect(p.requiresExternalVerification, isFalse);
      expect(p.blockedNoteIds, ['n1']);
      expect(
        p.resultingManifest.notes.firstWhere((n) => n.dto.id == 'n1').sha256,
        'h-testo',
      );
      expect(p.uploads.map((u) => u.entityId), ['n2']);
      expect(p.downloads.where((d) => d.entityId == 'n1'), isEmpty);
      expect(p.applyNotes.where((a) => a.dto.id == 'n1'), isEmpty);
      expect(p.nextBaseState.files['notes/n1.md']!.etag, 'e1');
      expect(p.nextBaseState.notes['n1']!.contentHash, 'h-testo');
      expect(hasWarning(p, WebDavWarningCode.incoherentRemoteFile), isTrue);
    });

    test('allegato bloccato: manifest invariato, hash mai adottato, '
        'resto libero', () {
      final p = plan(
        localAttachments: [la('a1')],
        localNotes: [ln('n2', content: 'nuova', dirty: true)],
        remoteAttachments: [ra('a1')],
        base: baseWith(
          attachments: {'a1': baseAtt('a1')},
          files: {
            'attachments/a1.pdf': const WebDavRemoteFileFingerprint(
              etag: 'e1',
              sizeBytes: 100,
              mtimeMillis: t0,
            ),
          },
        ),
        files: [attFile('a1', etag: 'e2', size: 100, mtime: t0 + hour)],
        blockedAttachments: {'a1'},
      );
      expect(p.requiresExternalVerification, isFalse);
      expect(p.blockedAttachmentIds, ['a1']);
      expect(p.resultingManifest.attachments.single.dto.sha256, 'sha-a');
      expect(p.uploads.map((u) => u.entityId), ['n2']);
      expect(p.nextBaseState.files['attachments/a1.pdf']!.etag, 'e1');
      expect(p.nextBaseState.attachments['a1']!.sha256, 'sha-a');
      expect(p.postManifestFileDeletions, isEmpty);
    });
  });
}
