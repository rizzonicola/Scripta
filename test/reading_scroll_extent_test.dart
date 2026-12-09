import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/l10n/app_localizations.dart';
import 'package:scripta/core/l10n/localization_delegates.dart';
import 'package:scripta/features/editor/presentation/markdown_rendered_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// La [`ListView.builder`] della vista di lettura è virtualizzata: lo
/// `maxScrollExtent` è una stima basata sui soli blocchi montati. Se la
/// finestra di cache è troppo piccola la stima oscilla a ogni drag e la
/// scrollbar "salta". Questo test misura la stima durante uno scroll reale e
/// fallisce se torna instabile.
void main() {
  testWidgets('la stima dello scroll resta stabile mentre si scorre', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final buffer = StringBuffer();
    for (var i = 0; i < 120; i++) {
      buffer.writeln('## Sezione $i');
      buffer.writeln();
      buffer.writeln('Paragrafo $i con testo variabile. ' * (1 + i % 7));
      buffer.writeln();
      if (i % 9 == 0) {
        buffer.writeln('```dart');
        buffer.writeln('void main() { print($i); }');
        buffer.writeln('```');
        buffer.writeln();
      }
    }

    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: kAppLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: MarkdownRenderedView(
              title: 'Lunga',
              content: buffer.toString(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final list = find.byKey(const ValueKey('markdown-formatted-listview'));
    final scrollable = tester.state<ScrollableState>(
      find.descendant(of: list, matching: find.byType(Scrollable)).first,
    );
    final position = scrollable.position;

    // I primi drag assestano la stima iniziale; poi si controlla che resti
    // stabile per tutta la durata dello scroll.
    final extents = <double>[];
    for (var i = 0; i < 10; i++) {
      await tester.drag(list, const Offset(0, -500));
      await tester.pump();
      if (i >= 2) extents.add(position.maxScrollExtent);
    }

    final minExtent = extents.reduce((a, b) => a < b ? a : b);
    final maxExtent = extents.reduce((a, b) => a > b ? a : b);
    final drift = (maxExtent - minExtent) / minExtent;
    expect(
      drift,
      lessThan(0.08),
      reason:
          'maxScrollExtent oscilla troppo: la scrollbar salterebbe '
          '(${minExtent.toStringAsFixed(0)}..${maxExtent.toStringAsFixed(0)})',
    );
  });
}
