// Regressione per il mapping blocco → offset sorgente di quote e alert.
//
// La memoria di scroll del reader lavora su offset del SORGENTE Markdown, ma
// il testo dei blocchi quote/alert non contiene i marker `>` né la riga
// `[!TYPE]`. Se l'ancora del blocco puntasse al corpo (o all'inizio del
// tratto), tornando sulla nota si atterrerebbe qualche riga più in basso (o
// addirittura in cima): qui si verifica che l'offset salvato con la quote in
// cima alla viewport coincida con l'inizio della riga `> [!NOTE]`.

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/l10n/app_localizations.dart';
import 'package:scripta/core/l10n/localization_delegates.dart';
import 'package:scripta/features/editor/presentation/markdown_rendered_view.dart';
import 'package:scripta/features/editor/presentation/note_scroll_memory.dart';
import 'package:shared_preferences/shared_preferences.dart';

const ValueKey<String> _kListKey = ValueKey<String>(
  'markdown-formatted-listview',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(NoteScrollMemory.clear);
  tearDown(NoteScrollMemory.clear);

  testWidgets('quote/alert: l\'ancora sorgente parte dalla riga [!NOTE]', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final before = List<String>.generate(
      30,
      (i) => 'Paragrafo $i prima della quote con testo di riempimento.',
    ).join('\n\n');
    const quote =
        '> [!NOTE]\n'
        '> Prima riga della quote.\n'
        '> Seconda riga della quote.\n'
        '> Terza riga della quote.';
    final after = List<String>.generate(
      30,
      (i) => 'Paragrafo $i dopo la quote con testo di riempimento.',
    ).join('\n\n');
    final content = '$before\n\n$quote\n\n$after';

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: kAppLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ProviderScope(
            child: MarkdownRenderedView(
              title: 'Mapping quote',
              content: content,
              noteId: 'quote-mapping-test',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 30 paragrafi prima della quote: l'item della quote segue quelli.
    const quoteKey = ValueKey<String>('rendered-block-30');
    final scrollable = find
        .descendant(
          of: find.byKey(_kListKey),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      find.byKey(quoteKey),
      300,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();

    // Porta la cima della quote sul bordo superiore della viewport: la
    // frazione visibile è 0, quindi l'offset salvato è l'ancora del blocco.
    final quoteTop = tester.getTopLeft(find.byKey(quoteKey)).dy;
    final viewportTop = tester.getTopLeft(find.byKey(_kListKey)).dy;
    final position = tester.state<ScrollableState>(scrollable).position;
    position.jumpTo(
      (position.pixels + (quoteTop - viewportTop)).clamp(
        0.0,
        position.maxScrollExtent,
      ),
    );
    await tester.pumpAndSettle();

    final saved = NoteScrollMemory.sourceOffsetFor('quote-mapping-test');
    expect(saved, isNotNull);
    expect(saved, closeTo(content.indexOf('> [!NOTE]'), 2));
  });
}
