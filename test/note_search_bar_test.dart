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

      // Il riquadro del campo si evidenzia quando ha il focus. Si cerca il
      // bordo colorato, non un tipo di widget: il rifattorizzazione della
      // chrome non deve rompere il test.
      Color? ringBorderColor() {
        for (final box in tester.widgetList<DecoratedBox>(
          find.descendant(
            of: find.byType(NoteSearchBar),
            matching: find.byType(DecoratedBox),
          ),
        )) {
          final decoration = box.decoration;
          if (decoration is BoxDecoration && decoration.border is Border) {
            final border = decoration.border! as Border;
            final sides = [
              border.top,
              border.right,
              border.bottom,
              border.left,
            ];
            // Il riquadro del campo ha il bordo su tutti i lati; il bordo
            // inferiore della barra ne ha uno solo.
            if (sides.every((s) => s.width > 0)) {
              return border.top.color;
            }
          }
        }
        return null;
      }

      expect(ringBorderColor(), theme.colorScheme.primary);

      // Il testo suggerimento è centrato verticalmente nel campo.
      final hint = find.text('Cerca nella nota...');
      expect(hint, findsOneWidget);
      expect(
        tester.getRect(hint).center.dy,
        moreOrLessEquals(
          tester.getRect(find.byType(TextField)).center.dy,
          epsilon: 1.5,
        ),
      );

      // Focus perso: il bordo si spegne; focus riacquisito: torna primario.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      expect(ringBorderColor(), Colors.transparent);
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
      expect(ringBorderColor(), theme.colorScheme.primary);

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
