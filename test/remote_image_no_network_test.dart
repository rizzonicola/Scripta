import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/l10n/app_localizations.dart';
import 'package:scripta/core/l10n/localization_delegates.dart';
import 'package:scripta/features/editor/presentation/markdown_rendered_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Privacy: una nota (magari importata o ricevuta via sync, quindi non
// fidata) che contiene un'immagine remota Markdown NON deve far partire
// richieste HTTP alla semplice apertura in lettura — sarebbe un tracking
// pixel che rivela IP e momento di lettura a un host arbitrario. Il
// rendering deve limitarsi a mostrare il testo alternativo.
//
// Il test installa un HttpOverrides che registra ogni tentativo di creare
// un HttpClient e ogni URL richiesto, rispondendo 404 senza rete vera:
// se il renderer prova a scaricare l'immagine, il tentativo viene visto
// (e l'asserzione finale fallisce) invece di uscire davvero in rete.

class _RecordingHttpOverrides extends HttpOverrides {
  int clientsCreated = 0;
  final List<Uri> requestedUrls = <Uri>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    clientsCreated++;
    return _FakeHttpClient(this);
  }
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._recorder);

  final _RecordingHttpOverrides _recorder;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    _recorder.requestedUrls.add(url);
    return _FakeHttpClientRequest();
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    _recorder.requestedUrls.add(url);
    return _FakeHttpClientRequest();
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClientRequest implements HttpClientRequest {
  @override
  HttpHeaders get headers => _FakeHttpHeaders();

  @override
  Future<HttpClientResponse> close() async => _FakeHttpClientResponse();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClientResponse extends Stream<List<int>>
    implements HttpClientResponse {
  @override
  int get statusCode => HttpStatus.notFound;

  @override
  int get contentLength => 0;

  @override
  HttpHeaders get headers => _FakeHttpHeaders();

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  bool get isRedirect => false;

  @override
  bool get persistentConnection => false;

  @override
  String get reasonPhrase => 'Not Found';

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<List<int>>.empty().listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'immagine remota in nota: nessuna richiesta HTTP, alt text visibile',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final recorder = _RecordingHttpOverrides();
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = recorder;
      addTearDown(() => HttpOverrides.global = previousOverrides);

      // Niente addTearDown per questo handle: la verifica "nessun
      // SemanticsHandle attivo" del framework gira alla fine del corpo del
      // test, PRIMA dei tearDown, quindi va disposto esplicitamente in
      // fondo al test (vedi sotto).
      final semantics = tester.ensureSemantics();

      await tester.pumpWidget(
        const ProviderScope(
          child: MaterialApp(
            localizationsDelegates: kAppLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: MarkdownRenderedView(
                title: 'Nota con immagine remota',
                content:
                    'Prima dell\'immagine.\n\n'
                    '![testo alternativo](https://example.invalid/i.png)\n\n'
                    'Dopo l\'immagine.',
              ),
            ),
          ),
        ),
      );
      // Più frame + tempo virtuale: se il caricamento partisse in modo
      // asincrono (post-frame, debounce), deve avere modo di manifestarsi.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(seconds: 1));

      expect(
        recorder.requestedUrls,
        isEmpty,
        reason:
            'aprire la nota non deve contattare example.invalid '
            '(tracking pixel): richieste viste: ${recorder.requestedUrls}',
      );
      expect(
        recorder.clientsCreated,
        0,
        reason: 'nessun HttpClient deve essere creato per il rendering',
      );
      expect(
        find.byType(Image),
        findsNothing,
        reason: 'nessun widget Image (NetworkImage) per URL remoti',
      );

      // L'alt text resta leggibile: la vista espone il testo reso del
      // blocco come etichetta Semantics (vedi _buildItem).
      expect(
        find.bySemanticsLabel(RegExp('testo alternativo')),
        findsWidgets,
        reason:
            'il testo alternativo deve essere mostrato al posto '
            'dell\'immagine remota',
      );

      semantics.dispose();
    },
  );
}
