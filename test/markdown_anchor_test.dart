import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/l10n/app_localizations.dart';
import 'package:scripta/core/l10n/localization_delegates.dart';
import 'package:scripta/core/utils/markdown_anchor.dart';
import 'package:scripta/features/editor/presentation/markdown_rendered_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Link interni `#ancora` (issue #10): slug in stile GitHub, duplicati,
// percent-decoding del frammento e aggancio dello scroll nella vista.

/// Risoluzione completa come la fa la vista: slug del frammento → indice
/// del titolo, `null` se il link non è interno o l'ancora non esiste.
int? _resolve(String url, List<String> titles) {
  final anchor = markdownInternalAnchorSlug(url);
  if (anchor == null) return null;
  return markdownAnchorIndex(titles)[anchor];
}

/// Canale piattaforma di url_launcher: in test non c'è il registrant dei
/// plugin, quindi `launchUrl` arriva qui come metodo `launch`.
const _urlLauncherChannel = MethodChannel('plugins.flutter.io/url_launcher');

/// Monta la vista di lettura su una viewport 400x800. Restituisce
/// l'handle semantics, da chiudere nel corpo del test (la verifica del
/// framework gira prima dei callback di addTearDown). [launchedUrls]
/// raccoglie gli URL che raggiungono `launchUrl`.
Future<SemanticsHandle> _pumpNote(
  WidgetTester tester,
  String content, {
  List<String>? launchedUrls,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  // flutter_md disegna il testo col painter (niente TextRange): i blocchi
  // si trovano dalla semantics label, che è il testo reso del blocco.
  final semantics = tester.ensureSemantics();
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (methodCall) async => null,
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    _urlLauncherChannel,
    (methodCall) async {
      if (methodCall.method == 'launch') {
        launchedUrls?.add(
          (methodCall.arguments as Map<Object?, Object?>)['url']! as String,
        );
      }
      return true;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _urlLauncherChannel,
      null,
    ),
  );
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final container = ProviderContainer();
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        localizationsDelegates: kAppLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: MarkdownRenderedView(title: 'Nota', content: content),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  return semantics;
}

double _scrollOffset(WidgetTester tester) => tester
    .state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(const ValueKey('markdown-formatted-listview')),
            matching: find.byType(Scrollable),
          )
          .first,
    )
    .position
    .pixels;

/// Tocca il testo del link: è all'inizio della riga del suo blocco.
Future<void> _tapLink(WidgetTester tester, String label) async {
  final rect = tester.getRect(find.bySemanticsLabel(label));
  await tester.tapAt(rect.topLeft + const Offset(40, 10));
  await tester.pumpAndSettle();
  // Lascia scadere il Timer aptico da 200 ms (vedi selection_recall).
  await tester.pump(const Duration(seconds: 1));
}

/// Il titolo [label] è montato e dentro la viewport 400x800.
void _expectHeadingInViewport(WidgetTester tester, String label) {
  final rect = tester.getRect(
    find.bySemanticsLabel(label, skipOffstage: false),
  );
  expect(rect.top, greaterThanOrEqualTo(0), reason: label);
  expect(rect.bottom, lessThanOrEqualTo(800), reason: label);
}

void main() {
  group('markdownHeadingSlug', () {
    test('minuscolo, accenti conservati, punteggiatura rimossa', () {
      expect(markdownHeadingSlug('Città è Bella!'), 'città-è-bella');
      expect(markdownHeadingSlug("L'Italia: perché?"), 'litalia-perché');
      expect(markdownHeadingSlug('Über Café — 2026'), 'über-café--2026');
      expect(markdownHeadingSlug('naïve façade'), 'naïve-façade');
    });

    test('trattino, underscore e numeri restano', () {
      expect(markdownHeadingSlug('Sezione_1 - parte 2'), 'sezione_1---parte-2');
      expect(markdownHeadingSlug('C++ e C#'), 'c-e-c');
    });

    test('spazi multipli diventano trattini multipli, bordi tagliati', () {
      expect(markdownHeadingSlug('Titolo  con   spazi'), 'titolo--con---spazi');
      expect(markdownHeadingSlug('  Titolo  '), 'titolo');
    });

    test('emoji rimossa come GitHub (lo spazio resta un trattino)', () {
      expect(markdownHeadingSlug('Novità 🎉 in arrivo'), 'novità--in-arrivo');
    });

    test('titolo di sola punteggiatura: slug vuoto', () {
      expect(markdownHeadingSlug('!!!'), '');
      expect(markdownHeadingSlug('—'), '');
      expect(markdownHeadingSlug(''), '');
      expect(markdownHeadingSlug('   '), '');
    });
  });

  group('markdownHeadingAnchors', () {
    test('duplicati con suffisso -1, -2 in ordine di apparizione', () {
      expect(
        markdownHeadingAnchors(['Sezione', 'Altro', 'Sezione', 'sezione']),
        ['sezione', 'altro', 'sezione-1', 'sezione-2'],
      );
    });

    test('collisione con un titolo che già finisce in -1', () {
      // Il titolo letterale «Sezione 1» occupa sezione-1: il secondo
      // duplicato di «Sezione» salta a sezione-2.
      expect(markdownHeadingAnchors(['Sezione 1', 'Sezione', 'Sezione']), [
        'sezione-1',
        'sezione',
        'sezione-2',
      ]);
      // Ordine inverso: «Sezione 1» arriva dopo e si sposta a sezione-1-1.
      expect(markdownHeadingAnchors(['Sezione', 'Sezione', 'Sezione 1']), [
        'sezione',
        'sezione-1',
        'sezione-1-1',
      ]);
    });

    test('slug vuoti non reclamano ancore', () {
      expect(markdownHeadingAnchors(['!!!', '???', 'Titolo']), [
        '',
        '',
        'titolo',
      ]);
      expect(markdownAnchorIndex(['!!!', 'Titolo']), {'titolo': 1});
    });
  });

  group('markdownInternalAnchorSlug e risoluzione', () {
    const titles = ['Introduzione', 'Titolo con spazi', 'Città', 'Città'];

    test('ancora semplice e duplicati', () {
      expect(_resolve('#introduzione', titles), 0);
      expect(_resolve('#città', titles), 2);
      expect(_resolve('#città-1', titles), 3);
    });

    test('frammento percent-encoded (spazi e UTF-8)', () {
      expect(_resolve('#titolo%20con%20spazi', titles), 1);
      expect(_resolve('#citt%C3%A0', titles), 2);
      expect(_resolve('#citt%C3%A0-1', titles), 3);
    });

    test('normalizzazione: maiuscole e spazi nel frammento', () {
      expect(_resolve('#Titolo%20Con%20Spazi', titles), 1);
      expect(_resolve('#INTRODUZIONE', titles), 0);
    });

    test('ancora assente, # nudo e frammento vuoto: nessuna destinazione', () {
      expect(_resolve('#non-esiste', titles), isNull);
      expect(markdownInternalAnchorSlug('#'), '');
      expect(_resolve('#', titles), isNull);
      expect(_resolve('#%20', titles), isNull);
      expect(_resolve('#!!!', titles), isNull);
    });

    test('percent-encoding invalido: ripiego senza errori', () {
      expect(markdownInternalAnchorSlug('#%zz'), 'zz');
      expect(markdownInternalAnchorSlug('#citt%C3%28'), 'cittc328');
      expect(_resolve('#%zz', titles), isNull);
    });

    test('link non interni restituiscono null (percorso esterno)', () {
      expect(markdownInternalAnchorSlug('https://example.com/#frag'), isNull);
      expect(markdownInternalAnchorSlug('http://example.com'), isNull);
      expect(markdownInternalAnchorSlug('mailto:mario@example.com'), isNull);
      expect(markdownInternalAnchorSlug('/relativo#frag'), isNull);
      expect(markdownInternalAnchorSlug('javascript:alert(1)'), isNull);
      expect(markdownInternalAnchorSlug(''), isNull);
    });
  });

  testWidgets('tocco su link #ancora scorre al titolo; ancora assente no', (
    tester,
  ) async {
    final filler = List<String>.generate(
      160,
      (i) =>
          'Paragrafo numero $i con abbastanza testo da occupare spazio '
          'verticale nella lista di lettura virtualizzata.',
    ).join('\n\n');
    final semantics = await _pumpNote(
      tester,
      '[Ancora assente](#non-esiste)\n\n'
      '[Vai alla sezione](#sezione-finale)\n\n'
      '$filler\n\n'
      '## Sezione finale\n\n'
      'Testo finale.',
    );

    expect(_scrollOffset(tester), 0);
    expect(
      find.bySemanticsLabel('Sezione finale', skipOffstage: false),
      findsNothing,
    );

    // Ancora inesistente: nessun movimento, nessun errore.
    await _tapLink(tester, 'Ancora assente');
    expect(_scrollOffset(tester), 0);

    // Ancora valida: scroll fino al titolo in fondo, dentro la viewport.
    await _tapLink(tester, 'Vai alla sezione');
    expect(_scrollOffset(tester), greaterThan(0));
    _expectHeadingInViewport(tester, 'Sezione finale');
    semantics.dispose();
  });

  testWidgets(
    'blocchi eterogenei: i riprovi raggiungono il titolo oltre i code block',
    (tester) async {
      // Paragrafi corti, poi code block molto lunghi, titolo, altra coda:
      // la stima proporzionale singola atterrava migliaia di pixel prima
      // del titolo (montato in cache ma fuori viewport) e il riprovo unico
      // si esauriva lì. Il loop limitato deve portarlo a schermo.
      final shorts = List<String>.generate(
        100,
        (i) => 'Breve $i.',
      ).join('\n\n');
      final code = List<String>.generate(
        6,
        (b) =>
            '```\n${List<String>.generate(200, (i) => 'riga $b-$i').join('\n')}\n```',
      ).join('\n\n');
      final tail = List<String>.generate(100, (i) => 'Coda $i.').join('\n\n');
      final semantics = await _pumpNote(
        tester,
        '[Vai](#sezione-bersaglio)\n\n$shorts\n\n$code\n\n'
        '## Sezione bersaglio\n\nTesto bersaglio.\n\n$tail',
      );

      await _tapLink(tester, 'Vai');
      expect(_scrollOffset(tester), greaterThan(0));
      _expectHeadingInViewport(tester, 'Sezione bersaglio');
      semantics.dispose();
    },
  );

  testWidgets(
    'link esterno raggiunge launchUrl; titolo con formattazione inline no',
    (tester) async {
      final launched = <String>[];
      final filler = List<String>.generate(
        160,
        (i) =>
            'Paragrafo numero $i con abbastanza testo da occupare spazio '
            'verticale nella lista di lettura virtualizzata.',
      ).join('\n\n');
      final semantics = await _pumpNote(
        tester,
        '[Esterno](https://example.com/pagina)\n\n'
        '[Formattato](#titolo-grassetto)\n\n'
        '$filler\n\n'
        '## Titolo **grassetto**\n\n'
        'Testo finale.',
        launchedUrls: launched,
      );

      // Esterno: arriva a launchUrl con l'URL intatto, nessuno scroll.
      await _tapLink(tester, 'Esterno');
      expect(launched, ['https://example.com/pagina']);
      expect(_scrollOffset(tester), 0);

      // Interno verso un titolo con formattazione inline: slug sul testo
      // reso, scroll al titolo, launchUrl non viene più chiamato.
      await _tapLink(tester, 'Formattato');
      expect(launched, ['https://example.com/pagina']);
      _expectHeadingInViewport(tester, 'Titolo grassetto');
      semantics.dispose();
    },
  );

  testWidgets('titoli duplicati: #sezione-1 raggiunge il secondo', (
    tester,
  ) async {
    final filler = List<String>.generate(
      160,
      (i) =>
          'Paragrafo numero $i con abbastanza testo da occupare spazio '
          'verticale nella lista di lettura virtualizzata.',
    ).join('\n\n');
    final semantics = await _pumpNote(
      tester,
      '[Seconda](#sezione-1)\n\n'
      '## Sezione\n\n'
      '$filler\n\n'
      '## Sezione\n\n'
      'Testo della seconda sezione.',
    );

    await _tapLink(tester, 'Seconda');
    expect(_scrollOffset(tester), greaterThan(0));
    // Il primo titolo è fuori dalla cache: resta montato solo il secondo.
    expect(
      find.bySemanticsLabel('Sezione', skipOffstage: false),
      findsOneWidget,
    );
    _expectHeadingInViewport(tester, 'Sezione');
    semantics.dispose();
  });
}
