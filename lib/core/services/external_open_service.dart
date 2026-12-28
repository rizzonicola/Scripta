import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Da dove arriva una richiesta di apertura esterna.
///
/// La distinzione serve al drag & drop: un file trascinato va inserito nella
/// cartella già selezionata nell'app, mentre "Apri con Scripta" deve chiedere
/// la destinazione all'utente.
enum ExternalOpenSource { system, dragDrop }

/// Richiesta di apertura esterna con la sua provenienza.
class ExternalOpenRequest {
  const ExternalOpenRequest({required this.paths, required this.source});

  final List<String> paths;
  final ExternalOpenSource source;
}

typedef ExternalOpenListener = void Function(ExternalOpenRequest request);

/// File o cartelle che il sistema operativo chiede di aprire in Scripta:
/// "Apri con Scripta", argomenti della riga di comando e drag & drop.
///
/// Il servizio fa da punto d'ingresso unico e da coda: gli eventi possono
/// arrivare PRIMA che l'interfaccia sia pronta (avvio del processo con un file
/// da aprire, evento macOS consegnato durante il launch) e in quel caso
/// restano in [_pending] finché non viene registrato un listener.
///
/// La consegna è volutamente separata dall'elaborazione: qui si normalizzano
/// soltanto percorsi e URI, mentre file/cartelle vengono letti e trasformati
/// in note da `ExternalOpenProcessor` (con i notifier Riverpod già pronti).
class ExternalOpenService {
  ExternalOpenService._();

  static final ExternalOpenService instance = ExternalOpenService._();

  static const MethodChannel _channel = MethodChannel(
    'io.github.scripta/external_open',
  );

  /// Argomenti che iniziano con un trattino sono opzioni del motore Flutter
  /// (o della riga di comando), non file da aprire.
  static Iterable<String> commandLineTargets(List<String> arguments) =>
      arguments.where((arg) => arg.isNotEmpty && !arg.startsWith('-'));

  /// `true` sulle piattaforme in cui esiste un ingresso nativo: desktop
  /// (riga di comando, Finder/Explorer) e Android ("Apri con Scripta").
  static bool get isSupported =>
      Platform.isLinux ||
      Platform.isMacOS ||
      Platform.isWindows ||
      Platform.isAndroid;

  /// Piattaforme in cui il nativo conserva gli eventi arrivati prima che il
  /// canale Dart sia pronto. Linux e Windows passano i file negli argomenti.
  static bool get _usesNativePendingQueue =>
      Platform.isMacOS || Platform.isAndroid;

  static final RegExp _windowsDrivePath = RegExp(r'^[A-Za-z]:[\\/]');
  static final RegExp _uriScheme = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*):');

  /// Schemi URI da rifiutare anche senza `//` (R-12). Uno schema sconosciuto
  /// senza `//` (es. `nota:1.md`, nome POSIX legittimo, o `C:nota.md`
  /// drive-relative) è trattato come percorso relativo: al massimo il file
  /// non esiste, nessun handler viene mai invocato.
  static const Set<String> _rejectedSchemes = {
    'http',
    'https',
    'ftp',
    'content',
    'javascript',
    'data',
    'blob',
    'about',
    'mailto',
    'tel',
    'sms',
    'geo',
    'market',
    'intent',
  };

  /// Percorsi massimi accettati per singola richiesta (ATT-05/14): oltre,
  /// l'eccesso viene scartato invece di accodare lavoro illimitato.
  static const int maxPathsPerRequest = 5000;

  /// Richieste in attesa massime prima che l'interfaccia si colleghi.
  static const int maxPendingRequests = 32;

  /// Accetta un percorso nativo oppure un URI `file://` (Linux e macOS
  /// passano i file aperti come URI, anche quando contengono spazi o caratteri
  /// percent-encoded). Restituisce `null` per valori vuoti o non-file.
  ///
  /// Schemi diversi da `file:` (es. `https://…` passato da un gestore `%U`)
  /// vengono rifiutati invece di essere trattati come percorsi relativi, e
  /// un URI `file://host/…` con host non locale viene rifiutato: su Windows
  /// diventerebbe un percorso UNC con possibile accesso SMB verso un host
  /// arbitrario (ATT-14). Un percorso UNC esplicito `\\server\share` resta
  /// accettato: è così che Explorer consegna un file trascinato da una
  /// condivisione già montata dall'utente.
  static String? normalizeOpenTarget(String raw) {
    var value = raw.trim();
    if (value.length >= 2 &&
        ((value.startsWith('"') && value.endsWith('"')) ||
            (value.startsWith("'") && value.endsWith("'")))) {
      value = value.substring(1, value.length - 1).trim();
    }
    if (value.isEmpty) return null;
    // Caratteri di controllo in un percorso: mai legittimi, spesso un
    // tentativo di confondere log/UI.
    if (value.runes.any((r) => r < 0x20 || r == 0x7F)) return null;

    // Su Windows `C:\...` e `\\server\share` non sono URI: vanno restituiti
    // prima di `Uri.tryParse`, che li interpreterebbe come schemi.
    if (_windowsDrivePath.hasMatch(value) || value.startsWith(r'\\')) {
      return value;
    }

    if (value.toLowerCase().startsWith('file:')) {
      try {
        final uri = Uri.parse(value);
        final host = uri.host.toLowerCase();
        if (host.isNotEmpty && host != 'localhost') return null;
        // `localhost` è locale, ma va rimosso prima della conversione:
        // fuori da Windows `Uri.toFilePath` rifiuta qualunque authority,
        // mentre su Windows produrrebbe un percorso UNC `\\localhost\...`
        // invece del percorso locale equivalente a `file:///…`.
        return (host == 'localhost' ? uri.replace(host: '') : uri).toFilePath();
      } catch (_) {
        return null;
      }
    }
    final scheme = _uriScheme.firstMatch(value)?.group(1)?.toLowerCase();
    if (scheme != null &&
        (_rejectedSchemes.contains(scheme) ||
            value.substring(scheme.length + 1).startsWith('//'))) {
      return null;
    }

    return value;
  }

  final List<ExternalOpenRequest> _pending = <ExternalOpenRequest>[];
  final Set<ExternalOpenListener> _listeners = <ExternalOpenListener>{};

  bool _initialized = false;

  /// Registra il metodo nativo e accoda gli eventuali file passati sulla riga
  /// di comando. Va chiamato una sola volta, subito dopo il binding Flutter.
  Future<void> initialize(List<String> arguments) async {
    if (!isSupported) return;

    if (!_initialized) {
      _initialized = true;
      _channel.setMethodCallHandler(_handleNativeCall);
    }
    addPaths(commandLineTargets(arguments));
  }

  /// Collega l'interfaccia. Gli eventi arrivati prima di questo momento
  /// vengono consegnati subito; su macOS e Android si chiede anche al nativo
  /// se ha messo da parte file aperti durante il launch.
  void attach(ExternalOpenListener listener) {
    if (!isSupported) return;
    if (_listeners.add(listener)) {
      _flushPending();
      if (_usesNativePendingQueue) {
        unawaited(_requestPendingFromNative());
      }
    }
  }

  void detach(ExternalOpenListener listener) {
    _listeners.remove(listener);
  }

  /// Elimina le copie in cache dopo l'elaborazione. Solo Android: sulle altre
  /// piattaforme i percorsi sono file reali dell'utente e non vanno toccati.
  Future<void> releasePaths(Iterable<String> paths) async {
    if (!Platform.isAndroid || paths.isEmpty) return;
    try {
      await _channel.invokeMethod<void>(
        'release',
        paths.toList(growable: false),
      );
    } catch (_) {
      // Pulizia best-effort: i residui vengono rimossi al prossimo avvio.
    }
  }

  /// Ingerisce percorsi o URI da qualunque sorgente (drag & drop, test,
  /// argomenti già normalizzati). [source] distingue l'apertura richiesta dal
  /// sistema dal trascinamento sulla finestra.
  void addPaths(
    Iterable<String> rawPaths, {
    ExternalOpenSource source = ExternalOpenSource.system,
  }) {
    if (!isSupported) return;

    final targets = <String>[];
    for (final raw in rawPaths) {
      if (targets.length >= maxPathsPerRequest) break;
      final path = normalizeOpenTarget(raw);
      if (path != null) targets.add(path);
    }
    if (targets.isEmpty) return;

    _deliver(ExternalOpenRequest(paths: targets, source: source));
  }

  void _deliver(ExternalOpenRequest request) {
    if (_listeners.isEmpty) {
      // Coda limitata (ATT-14): richieste a raffica prima dell'avvio UI non
      // devono accumulare picker e lavoro senza tetto.
      if (_pending.length >= maxPendingRequests) return;
      _pending.add(request);
      return;
    }
    for (final listener in _listeners.toList(growable: false)) {
      listener(request);
    }
  }

  void _flushPending() {
    if (_pending.isEmpty) return;
    final pending = List<ExternalOpenRequest>.of(_pending);
    _pending.clear();
    for (final listener in _listeners.toList(growable: false)) {
      for (final request in pending) {
        listener(request);
      }
    }
  }

  /// Su macOS/Android l'evento nativo può scattare prima che il canale Dart
  /// sia pronto: il nativo conserva i percorsi e li restituisce qui. Se il
  /// canale non è ancora registrato si riprova per un secondo circa, senza
  /// bloccare l'avvio.
  Future<void> _requestPendingFromNative([int attempt = 0]) async {
    try {
      final pending = await _channel.invokeMethod<List<Object?>>('ready');
      if (pending != null) {
        addPaths(pending.whereType<String>());
      }
    } on MissingPluginException {
      if (attempt >= 9 || _listeners.isEmpty) return;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (_listeners.isNotEmpty) {
        await _requestPendingFromNative(attempt + 1);
      }
    } catch (_) {
      // Nessun canale nativo (o implementazione assente): gli eventi
      // successivi arriveranno comunque da `open` o dagli argomenti.
    }
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (call.method == 'open') {
      final arguments = call.arguments;
      if (arguments is List) {
        addPaths(arguments.whereType<String>());
      }
    }
    return null;
  }
}
