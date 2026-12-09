import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/l10n/app_localizations.dart';
import 'package:scripta/core/l10n/localization_delegates.dart';
import 'package:scripta/core/theme/app_theme.dart';
import 'package:scripta/features/editor/presentation/markdown_editor_field.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  Widget buildField({
    required TextEditingController title,
    required TextEditingController content,
    TextRange? match,
    ThemeData? theme,
  }) {
    return ProviderScope(
      child: MaterialApp(
        theme: theme,
        localizationsDelegates: kAppLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: MarkdownEditorField(
            titleController: title,
            contentController: content,
            activeSearchMatch: match,
          ),
        ),
      ),
    );
  }

  ScrollController controllerOf(WidgetTester tester) {
    final view = tester.widget<SingleChildScrollView>(
      find.byType(SingleChildScrollView),
    );
    return view.controller!;
  }

  testWidgets('un match in fondo al documento scorre il campo', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final title = TextEditingController(text: 'Titolo');
    final content = TextEditingController(
      text: List<String>.generate(
        80,
        (i) => 'Paragrafo numero $i con testo sufficiente a creare altezza.',
      ).join('\n\n'),
    );
    addTearDown(title.dispose);
    addTearDown(content.dispose);

    await tester.pumpWidget(buildField(title: title, content: content));
    await tester.pumpAndSettle();
    expect(controllerOf(tester).offset, 0);

    final start = content.text.indexOf('Paragrafo numero 70');
    await tester.pumpWidget(
      buildField(
        title: title,
        content: content,
        match: TextRange(start: start, end: start + 10),
      ),
    );
    await tester.pumpAndSettle();

    expect(controllerOf(tester).offset, greaterThan(0));
    expect(
      controllerOf(tester).offset,
      lessThanOrEqualTo(controllerOf(tester).position.maxScrollExtent),
    );
  });

  testWidgets('titolo e corpo non ereditano fill e contorno dal tema', (
    tester,
  ) async {
    final title = TextEditingController(text: 'Titolo');
    final content = TextEditingController(text: 'Corpo della nota');
    addTearDown(title.dispose);
    addTearDown(content.dispose);

    await tester.pumpWidget(
      buildField(title: title, content: content, theme: AppTheme.lightTheme()),
    );

    final decorations = tester
        .widgetList<TextField>(find.byType(TextField))
        .map((field) => field.decoration!)
        .toList();
    expect(decorations, hasLength(2));
    for (final decoration in decorations) {
      expect(decoration.filled, isFalse);
      expect(decoration.border, InputBorder.none);
      expect(decoration.enabledBorder, InputBorder.none);
      expect(decoration.focusedBorder, InputBorder.none);
    }
  });

  testWidgets('un match all\'inizio non sposta il campo', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final title = TextEditingController(text: 'Titolo');
    final content = TextEditingController(
      text: List<String>.generate(
        40,
        (i) => 'Paragrafo numero $i con testo sufficiente a creare altezza.',
      ).join('\n\n'),
    );
    addTearDown(title.dispose);
    addTearDown(content.dispose);

    await tester.pumpWidget(buildField(title: title, content: content));
    await tester.pumpAndSettle();

    await tester.pumpWidget(
      buildField(
        title: title,
        content: content,
        match: const TextRange(start: 0, end: 7),
      ),
    );
    await tester.pumpAndSettle();

    expect(controllerOf(tester).offset, 0);
  });

  testWidgets('il match segue il wrap di una riga lunga con emoji', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(500, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final title = TextEditingController(text: 'Titolo');
    final content = TextEditingController(
      text:
          '${List<String>.generate(60, (i) => 'riga $i 😀').join(' ')} '
          'ago finale',
    );
    addTearDown(title.dispose);
    addTearDown(content.dispose);

    await tester.pumpWidget(buildField(title: title, content: content));
    await tester.pumpAndSettle();

    final start = content.text.indexOf('ago finale');
    await tester.pumpWidget(
      buildField(
        title: title,
        content: content,
        match: TextRange(start: start, end: start + 3),
      ),
    );
    await tester.pumpAndSettle();

    expect(controllerOf(tester).offset, greaterThan(0));
  });
}
