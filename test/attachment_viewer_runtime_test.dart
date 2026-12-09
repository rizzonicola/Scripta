// Runtime reale dei due viewer con motori nativi/`dart:ui` (niente mock):
// pdfrx carica un PDF vero con PDFium, ImageViewerView decodifica un PNG vero.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/features/attachments/models/attachment_model.dart';
import 'package:scripta/features/attachments/presentation/attachment_viewer_page.dart';
import 'package:scripta/features/attachments/presentation/image_viewer.dart';
import 'package:scripta/features/attachments/presentation/pdf_viewer_impl.dart';
import 'package:scripta/features/attachments/providers/attachment_content_provider.dart';
import 'package:scripta/features/attachments/providers/attachments_provider.dart';

Future<void> _pumpUntil(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (finder.evaluate().isEmpty) {
    if (DateTime.now().isAfter(deadline)) {
      fail('widget non comparsa entro $timeout');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
  }
}

/// Come [_pumpUntil], ma avanza anche il tempo finto: serve alle animazioni
/// (es. `goToPage` di pdfrx) che senza `pump(durata)` non progrediscono.
Future<void> _pumpFramesUntil(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (finder.evaluate().isEmpty) {
    if (DateTime.now().isAfter(deadline)) {
      fail('widget non comparsa entro $timeout');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  late Directory cacheDir;

  setUpAll(() {
    // pdfrx chiede la cache via path_provider, che in `flutter test` non ha
    // plugin nativo: si risponde con una cartella temporanea vera.
    cacheDir = Directory.systemTemp.createTempSync('scripta_pdfrx_cache_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async =>
              call.method == 'getTemporaryDirectory' ? cacheDir.path : null,
        );
  });

  tearDownAll(() {
    try {
      cacheDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  testWidgets('PDF reale: pdfrx apre il documento e mostra la pagina', (
    tester,
  ) async {
    final file = File(p.join('test', 'fixtures', 'attachments', 'sample.pdf'));
    expect(file.existsSync(), isTrue);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PdfDocumentView(file: file)),
      ),
    );
    await _pumpUntil(tester, find.text('Page 1 of 1'));
    expect(find.text('Page 1 of 1'), findsOneWidget);

    // pdfrx pianifica un timer di 100 ms per il caricamento in background:
    // smontare il viewer e far scadere i timer evita il falso errore
    // "Timer is still pending" a fine test.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('immagine reale: decodifica limitata e nessun errore', (
    tester,
  ) async {
    final file = File(p.join('linux', 'packaging', 'icons', '256x256.png'));
    expect(file.existsSync(), isTrue);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ImageViewerView(file: file)),
      ),
    );
    await _pumpUntil(tester, find.byType(RawImage));
    expect(find.byType(RawImage), findsOneWidget);
    expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
  });

  testWidgets('PDF: la barra si nasconde da sola e il tocco la riporta', (
    tester,
  ) async {
    final file = File(p.join('test', 'fixtures', 'attachments', 'sample.pdf'));
    final model = AttachmentModel(
      id: 'a1',
      name: 'sample.pdf',
      folderId: null,
      kind: AttachmentKind.pdf,
      mime: 'application/pdf',
      sizeBytes: file.lengthSync(),
      sha256: 'a' * 64,
      isFavorite: false,
      isPinned: false,
      createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      deletedAt: null,
      uploadState: AttachmentUploadState.synced,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          attachmentsByIdProvider.overrideWithValue({'a1': model}),
          attachmentContentProvider.overrideWith(
            (ref, id) => ContentReady(file),
          ),
        ],
        child: const MaterialApp(
          home: AttachmentViewerPage(attachmentId: 'a1'),
        ),
      ),
    );
    await _pumpUntil(tester, find.text('Page 1 of 1'));
    expect(find.byType(AppBar), findsOneWidget);
    final chipFade = find.ancestor(
      of: find.text('Page 1 of 1'),
      matching: find.byType(AnimatedOpacity),
    );
    expect(tester.widget<AnimatedOpacity>(chipFade).opacity, 1);

    // Dopo 3 secondi barra e chip spariscono da soli.
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(AppBar), findsNothing);
    expect(tester.widget<AnimatedOpacity>(chipFade).opacity, 0);

    // Un tocco semplice sul documento la fa ricomparire.
    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(AppBar), findsOneWidget);

    // Un secondo tocco la nasconde subito.
    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(AppBar), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('PDF: al cambio pagina ricompare il chip', (
    tester,
  ) async {
    final file = File(
      p.join('test', 'fixtures', 'attachments', 'two_pages.pdf'),
    );
    final model = AttachmentModel(
      id: 'a2',
      name: 'two_pages.pdf',
      folderId: null,
      kind: AttachmentKind.pdf,
      mime: 'application/pdf',
      sizeBytes: file.lengthSync(),
      sha256: 'b' * 64,
      isFavorite: false,
      isPinned: false,
      createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      deletedAt: null,
      uploadState: AttachmentUploadState.synced,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          attachmentsByIdProvider.overrideWithValue({'a2': model}),
          attachmentContentProvider.overrideWith(
            (ref, id) => ContentReady(file),
          ),
        ],
        child: const MaterialApp(
          home: AttachmentViewerPage(attachmentId: 'a2'),
        ),
      ),
    );
    await _pumpUntil(tester, find.text('Page 1 of 2'));

    // Vai a pagina 2 dal chip (visibile all'apertura).
    await tester.tap(find.text('Page 1 of 2'));
    await _pumpUntil(tester, find.text('Go to page'));
    await tester.enterText(find.byType(TextField), '2');
    await tester.tap(find.text('Open'));
    await _pumpFramesUntil(tester, find.text('Page 2 of 2'));

    final chipFade = find.ancestor(
      of: find.text('Page 2 of 2'),
      matching: find.byType(AnimatedOpacity),
    );
    expect(tester.widget<AnimatedOpacity>(chipFade).opacity, 1);

    // Il chip si nasconde da solo dopo ~2 secondi.
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.widget<AnimatedOpacity>(chipFade).opacity, 0);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });
}
