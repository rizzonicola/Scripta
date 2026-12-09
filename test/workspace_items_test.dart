import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/features/attachments/models/attachment_model.dart';
import 'package:scripta/features/notes/models/note_model.dart';
import 'package:scripta/features/workspace/providers/workspace_items_provider.dart';

DateTime _t(int ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);

AttachmentModel _att(String id, int updated, {bool pinned = false, String name = 'x.pdf'}) =>
    AttachmentModel(
      id: id,
      name: name,
      folderId: null,
      kind: AttachmentKind.pdf,
      mime: 'application/pdf',
      sizeBytes: 1,
      sha256: 'a' * 64,
      isFavorite: false,
      isPinned: pinned,
      createdAt: _t(updated),
      updatedAt: _t(updated),
      deletedAt: null,
      uploadState: AttachmentUploadState.synced,
    );

NoteModel _note(String id, int updated, {bool pinned = false, String title = 't'}) => NoteModel(
  id: id,
  title: title,
  content: '',
  folderId: null,
  isFavorite: false,
  isPinned: pinned,
  orderIndex: 0,
  createdAt: _t(updated),
  updatedAt: _t(updated),
);

List<String> _ids(List<WorkspaceItemRef> refs) =>
    [for (final r in refs) '${r.isAttachment ? "a" : "n"}:${r.id}'];

void main() {
  test('senza allegati restituisce le sole note nello stesso ordine', () {
    final notes = [_note('2', 20), _note('1', 10)];
    final out = mergeWorkspaceItems(notes: notes, attachments: const [], order: NoteSortOrder.updatedDesc);
    expect(_ids(out), ['n:2', 'n:1']);
  });

  test('updatedDesc: merge per data, a parità prevalgono le note', () {
    final notes = [_note('n30', 30), _note('n10', 10)];
    final atts = [_att('a20', 20), _att('a10', 10)];
    final out = mergeWorkspaceItems(notes: notes, attachments: atts, order: NoteSortOrder.updatedDesc);
    expect(_ids(out), ['n:n30', 'a:a20', 'n:n10', 'a:a10']);
  });

  test('i fissati vengono prima, note e allegati insieme', () {
    final notes = [_note('np', 5, pinned: true), _note('n9', 90)];
    final atts = [_att('ap', 6, pinned: true), _att('a8', 80)];
    final out = mergeWorkspaceItems(notes: notes, attachments: atts, order: NoteSortOrder.updatedDesc);
    expect(_ids(out).take(2), ['a:ap', 'n:np']);
  });

  test('titleAsc ordina per nome senza distinguere maiuscole', () {
    final notes = [_note('nb', 1, title: 'Banana')];
    final atts = [_att('aa', 1, name: 'apple.pdf'), _att('ac', 1, name: 'Cherry.pdf')];
    final out = mergeWorkspaceItems(notes: notes, attachments: atts, order: NoteSortOrder.titleAsc);
    expect(_ids(out), ['a:aa', 'n:nb', 'a:ac']);
  });

  test('titleAsc usa il confronto naturale anche fra note e allegati', () {
    final notes = [_note('n2', 1, title: 'Nota 2')];
    final atts = [_att('a10', 1, name: 'Nota 10')];
    final out = mergeWorkspaceItems(notes: notes, attachments: atts, order: NoteSortOrder.titleAsc);
    expect(_ids(out), ['n:n2', 'a:a10']);
  });

  test('ordine personalizzato: note nell\'ordine dato, poi blocco allegati', () {
    final notes = [_note('n1', 1), _note('n2', 2)];
    final atts = [_att('a1', 100), _att('a2', 200), _att('ap', 5, pinned: true)];
    final out = mergeWorkspaceItems(notes: notes, attachments: atts, order: NoteSortOrder.custom);
    expect(_ids(out), ['n:n1', 'n:n2', 'a:ap', 'a:a2', 'a:a1']);
  });

  test('uguaglianza per valore di WorkspaceItemRefs', () {
    const a = WorkspaceItemRefs([WorkspaceItemRef.note('1'), WorkspaceItemRef.attachment('2')]);
    const b = WorkspaceItemRefs([WorkspaceItemRef.note('1'), WorkspaceItemRef.attachment('2')]);
    const c = WorkspaceItemRefs([WorkspaceItemRef.attachment('1')]);
    expect(a, b);
    expect(a, isNot(c));
  });
}
