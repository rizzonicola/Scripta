import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/l10n/app_localizations.dart';
import 'package:scripta/core/l10n/localization_delegates.dart';
import 'package:scripta/core/theme/app_theme.dart';
import 'package:scripta/features/editor/presentation/note_search_bar.dart';
import 'package:scripta/features/editor/providers/note_search_provider.dart';

void main() {
  testWidgets(
    'il bordo di focus prende tutto il riquadro chiaro e il testo è centrato',
    (tester) async {
      tester.view.physicalSize = const Size(360, 140);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final container = ProviderContainer(
        overrides: [
          noteSearchLowerContentProvider.overrideWithValue('test contenuto'),
        ],
      );
      addTearDown(container.dispose);
      final theme = AppTheme.darkTheme();
      final total = ValueNotifier<int>(0);
      addTearDown(total.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: theme,
            locale: const Locale('it'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: kAppLocalizationsDelegates,
            home: Scaffold(
              body: Column(
                children: [
                  NoteSearchBar(renderedTotal: total),
                  const Expanded(child: SizedBox()),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final ring = find.descendant(
        of: find.byType(NoteSearchBar),
        matching: find.byType(AnimatedContainer),
      );
      expect(ring, findsOneWidget);
      final decoration =
          tester.widget<AnimatedContainer>(ring).decoration! as BoxDecoration;
      expect(
        (decoration.border! as Border).top.color,
        theme.colorScheme.primary,
      );
      // Il riquadro chiaro contiene il campo, mentre lente e chiusura restano
      // fuori (layout storico, non la barra unica).
      expect(
        find.descendant(of: ring, matching: find.byType(TextField)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: ring, matching: find.byIcon(Icons.search_rounded)),
        findsNothing,
      );
      expect(
        find.descendant(of: ring, matching: find.byIcon(Icons.close_rounded)),
        findsNothing,
      );

      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.decoration!.focusedBorder, InputBorder.none);
      expect(field.textAlignVertical, TextAlignVertical.center);

      final hint = find.text('Cerca nella nota...');
      expect(hint, findsOneWidget);
      expect(
        tester.getRect(hint).center.dy,
        moreOrLessEquals(tester.getRect(ring).center.dy, epsilon: 1.5),
      );

      // Il contatore ha una colonna riservata: comparendo non sposta le frecce.
      final next = find.byIcon(Icons.keyboard_arrow_down_rounded);
      final before = tester.getTopLeft(next);
      await tester.enterText(find.byType(TextField), 'test');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('1/1'), findsOneWidget);
      final after = tester.getTopLeft(next);
      expect(after.dx, moreOrLessEquals(before.dx));
      expect(after.dy, moreOrLessEquals(before.dy));
    },
  );

  testWidgets('un tocco fuori chiude la ricerca, la tastiera nascosta no', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 240);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final container = ProviderContainer(
      overrides: [
        noteSearchLowerContentProvider.overrideWithValue('test contenuto'),
      ],
    );
    addTearDown(container.dispose);
    container.read(noteSearchProvider.notifier).open();
    final total = ValueNotifier<int>(0);
    addTearDown(total.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.darkTheme(),
          locale: const Locale('it'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: kAppLocalizationsDelegates,
          home: Scaffold(
            body: Column(
              children: [
                NoteSearchBar(renderedTotal: total),
                const Expanded(child: SizedBox.expand()),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(container.read(noteSearchProvider).isActive, isTrue);

    // Tocco dentro la barra: resta aperta.
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(container.read(noteSearchProvider).isActive, isTrue);

    // Tastiera nascosta / focus perso: resta aperta e "selezionata".
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    expect(container.read(noteSearchProvider).isActive, isTrue);

    // Tocco sul contenuto sotto la barra: chiude.
    await tester.tapAt(const Offset(180, 200));
    await tester.pump();
    expect(container.read(noteSearchProvider).isActive, isFalse);
  });
}
