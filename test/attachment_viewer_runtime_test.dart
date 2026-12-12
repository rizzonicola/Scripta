// Runtime reale dei due viewer con motori nativi/`dart:ui` (niente mock):
// pdfrx carica un PDF vero con PDFium, ImageViewerView decodifica un PNG vero.
import 'dart:io';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart' show PdfViewer;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:scripta/core/constants/app_constants.dart';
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

/// Allegato PDF minimo per i test del viewer: un solo punto da aggiornare se
/// il modello guadagna un campo.
AttachmentModel _pdfModel(String id, File file, String shaChar) =>
    AttachmentModel(
      id: id,
      name: p.basename(file.path),
      folderId: null,
      kind: AttachmentKind.pdf,
      mime: 'application/pdf',
      sizeBytes: file.lengthSync(),
      sha256: shaChar * 64,
      isFavorite: false,
      isPinned: false,
      createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      deletedAt: null,
      uploadState: AttachmentUploadState.synced,
    );

/// Monta il viewer su un allegato già risolto e attende la pagina indicata.
Future<void> _pumpViewer(
  WidgetTester tester,
  AttachmentModel model,
  File file,
  String pageLabel, {
  EdgeInsets? padding,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        attachmentsByIdProvider.overrideWithValue({model.id: model}),
        attachmentContentProvider.overrideWith((ref, id) => ContentReady(file)),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        builder: padding == null
            ? null
            : (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(padding: padding),
                child: child!,
              ),
        home: AttachmentViewerPage(attachmentId: model.id),
      ),
    ),
  );
  await _pumpUntil(tester, find.text(pageLabel));
}

/// Smonta il viewer e lascia scadere il timer di caricamento di pdfrx.
Future<void> _unmountViewer(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 2));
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
        locale: const Locale('en'),
        home: Scaffold(body: PdfDocumentView(file: file)),
      ),
    );
    await _pumpUntil(tester, find.text('Page 1 of 1'));
    expect(find.text('Page 1 of 1'), findsOneWidget);

    await _unmountViewer(tester);
  });

  testWidgets('PDF: riapre dalla pagina salvata in locale', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      '${AppConstants.prefPdfLastPagePrefix}a4': 2,
    });
    addTearDown(
      () => SharedPreferences.setMockInitialValues(<String, Object>{}),
    );

    final file = File(
      p.join('test', 'fixtures', 'attachments', 'two_pages.pdf'),
    );
    final model = _pdfModel('a4', file, 'd');

    await _pumpViewer(tester, model, file, 'Page 2 of 2');
    expect(find.text('Page 2 of 2'), findsOneWidget);

    await _unmountViewer(tester);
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

  testWidgets('PDF: la barra resta finché non tocchi; il tocco la nasconde', (
    tester,
  ) async {
    final file = File(p.join('test', 'fixtures', 'attachments', 'sample.pdf'));
    final model = _pdfModel('a1', file, 'a');

    await _pumpViewer(tester, model, file, 'Page 1 of 1');
    // La chrome è "visibile" quando l'utente può toccarla: l'opacity interna
    // è un dettaglio dell'animazione.
    final topBar = find.byKey(const ValueKey('viewerTopBar')).hitTestable();
    final chip = find.text('Page 1 of 1').hitTestable();
    expect(topBar, findsOneWidget);
    expect(chip, findsOneWidget);

    // La chrome non si nasconde da sola: resta finché l'utente non tocca.
    await tester.pump(const Duration(seconds: 5));
    expect(topBar, findsOneWidget);
    expect(chip, findsOneWidget);

    // Un tocco semplice sul documento nasconde barra e chip.
    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(topBar, findsNothing);
    expect(chip, findsNothing);

    // Un secondo tocco li riporta subito.
    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(topBar, findsOneWidget);
    expect(chip, findsOneWidget);

    await _unmountViewer(tester);
  });

  testWidgets('PDF: il toggle della chrome non sposta il documento', (
    tester,
  ) async {
    final file = File(p.join('test', 'fixtures', 'attachments', 'sample.pdf'));
    final model = _pdfModel('a7', file, 'f');

    // Padding artificiale: simula status bar e barra di navigazione. Senza
    // il fix il corpo seguiva gli inset e il PDF cambiava riquadro al toggle.
    await _pumpViewer(
      tester,
      model,
      file,
      'Page 1 of 1',
      padding: const EdgeInsets.fromLTRB(12, 40, 12, 24),
    );
    await tester.pump(const Duration(seconds: 1));

    final viewer = find.byType(PdfDocumentView);
    final visibleRect = tester.getRect(viewer);
    expect(visibleRect.top, 0);
    expect(visibleRect.left, 0);

    for (final barVisible in [false, true]) {
      await tester.tapAt(tester.getCenter(viewer));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byKey(const ValueKey('viewerTopBar')).hitTestable(),
        barVisible ? findsOneWidget : findsNothing,
      );
      expect(tester.getRect(viewer), visibleRect);
    }

    await _unmountViewer(tester);
  });

  testWidgets('PDF: con una selezione attiva il tap non mostra la barra', (
    tester,
  ) async {
    final file = File(
      p.join('test', 'fixtures', 'attachments', 'two_pages.pdf'),
    );
    final model = _pdfModel('a5', file, 'e');

    await _pumpViewer(tester, model, file, 'Page 1 of 2');

    final controller = tester
        .widget<PdfViewer>(find.byType(PdfViewer))
        .controller!;
    await tester.runAsync(
      () => controller.textSelectionDelegate.selectAllText(),
    );
    await tester.pump();
    expect(controller.textSelectionDelegate.hasSelectedText, isTrue);

    final topBar = find.byKey(const ValueKey('viewerTopBar')).hitTestable();
    final chip = find.text('Page 1 of 2').hitTestable();
    expect(topBar, findsOneWidget);

    // Tocco 1: cancella la selezione, la barra resta.
    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(controller.textSelectionDelegate.hasSelectedText, isFalse);
    expect(topBar, findsOneWidget);
    expect(chip, findsOneWidget);

    // Tocco 2: senza selezione torna il comportamento normale.
    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(topBar, findsNothing);
    expect(chip, findsNothing);

    // Con la barra già nascosta la selezione non la fa ricomparire.
    await tester.runAsync(
      () => controller.textSelectionDelegate.selectAllText(),
    );
    await tester.pump();
    expect(controller.textSelectionDelegate.hasSelectedText, isTrue);

    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(controller.textSelectionDelegate.hasSelectedText, isFalse);
    expect(topBar, findsNothing);

    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(topBar, findsOneWidget);

    await _unmountViewer(tester);
  });

  testWidgets('Android: il toggle nasconde e ripristina le barre di sistema', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final file = File(p.join('test', 'fixtures', 'attachments', 'sample.pdf'));
    final model = _pdfModel('a3', file, 'c');
    final calls = <Object?>[];
    const channel = MethodChannel('io.github.scripta/system_ui');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.arguments);
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );

    await _pumpViewer(tester, model, file, 'Page 1 of 1');
    // Lascia assestare i timer di pdfrx: un tap troppo presto viene ignorato.
    await tester.pump(const Duration(seconds: 1));
    expect(calls, isEmpty);

    SystemUiOverlayStyle viewerOverlay() => tester
        .widget<AnnotatedRegion<SystemUiOverlayStyle>>(
          find
              .descendant(
                of: find.byType(AttachmentViewerPage),
                matching: find.byType(AnnotatedRegion<SystemUiOverlayStyle>),
              )
              .first,
        )
        .value;
    final scaffoldColor = Theme.of(
      tester.element(find.byType(AttachmentViewerPage)),
    ).scaffoldBackgroundColor;
    expect(viewerOverlay().statusBarColor, scaffoldColor);

    // Tocco 1: nasconde. Tocco 2: ripristina. Il tap di pdfrx arriva dopo
    // la finestra del doppio tocco (~300 ms).
    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(calls, [true]);
    // Niente striscia colorata al posto delle barre nascoste.
    expect(viewerOverlay().statusBarColor, Colors.transparent);
    expect(viewerOverlay().systemNavigationBarColor, Colors.transparent);
    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(calls, [true, false]);
    expect(viewerOverlay().statusBarColor, scaffoldColor);

    // Chiusura del viewer mentre è a schermo intero: barre ripristinate.
    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(calls, [true, false, true]);
    await _unmountViewer(tester);
    expect(calls, [true, false, true, false]);
  });

  testWidgets('PDF: al cambio pagina ricompare il chip', (tester) async {
    final file = File(
      p.join('test', 'fixtures', 'attachments', 'two_pages.pdf'),
    );
    final model = _pdfModel('a2', file, 'b');

    await _pumpViewer(tester, model, file, 'Page 1 of 2');

    // Vai a pagina 2 dal chip (visibile all'apertura).
    await tester.tap(find.text('Page 1 of 2'));
    await _pumpUntil(tester, find.text('Go to page'));
    await tester.enterText(find.byType(TextField), '2');
    await tester.tap(find.text('Open'));
    await _pumpFramesUntil(tester, find.text('Page 2 of 2'));

    final topBar = find.byKey(const ValueKey('viewerTopBar')).hitTestable();
    final chip = find.text('Page 2 of 2').hitTestable();
    expect(chip, findsOneWidget);

    // Con la barra visibile il chip resta: fa parte della chrome permanente.
    await tester.pump(const Duration(seconds: 3));
    expect(topBar, findsOneWidget);
    expect(chip, findsOneWidget);

    // Con la barra nascosta un cambio pagina fa ricomparire solo il chip.
    await tester.tapAt(tester.getCenter(find.byType(PdfDocumentView)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(topBar, findsNothing);
    expect(chip, findsNothing);

    // Cambio pagina reale (scroll del viewer), non una callback invocata a mano.
    await tester.timedDrag(
      find.byType(PdfDocumentView),
      const Offset(0, 700),
      const Duration(milliseconds: 500),
    );
    await tester.pump();
    await _pumpFramesUntil(tester, find.text('Page 1 of 2'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(topBar, findsNothing);
    expect(find.text('Page 1 of 2').hitTestable(), findsOneWidget);

    // Il chip torna a nascondersi dopo ~2 secondi.
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Page 1 of 2').hitTestable(), findsNothing);

    await _unmountViewer(tester);
  });
}
