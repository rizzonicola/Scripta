// Runtime reale dei due viewer con motori nativi/`dart:ui` (niente mock):
// pdfrx carica un PDF vero con PDFium, ImageViewerView decodifica un PNG vero.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/features/attachments/presentation/image_viewer.dart';
import 'package:scripta/features/attachments/presentation/pdf_viewer_impl.dart';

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

void main() {
  late Directory cacheDir;

  setUpAll(() {
    // pdfrx chiede la cache via path_provider, che in `flutter test` non ha
    // plugin nativo: si risponde con una cartella temporanea vera.
    cacheDir = Directory.systemTemp.createTempSync('scripta_pdfrx_cache_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => call.method == 'getTemporaryDirectory'
              ? cacheDir.path
              : null,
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
    final file = File(
      p.join('linux', 'packaging', 'icons', '256x256.png'),
    );
    expect(file.existsSync(), isTrue);
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ImageViewerView(file: file))),
    );
    await _pumpUntil(tester, find.byType(RawImage));
    expect(find.byType(RawImage), findsOneWidget);
    expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
  });
}
