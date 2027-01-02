import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/database/note_hash_verifier.dart';
import '../core/events/note_activity_events.dart';
import '../core/events/note_mutation_events.dart';
import '../features/sync/providers/sync_provider.dart';

/// Attiva il controllo periodico dell'impronta delle note
/// ([NoteHashVerifier]): un blocco limitato per tick, solo con app in
/// primo piano e utente inattivo, mai durante una sync o subito dopo una
/// mutazione delle note. Sola manutenzione dell'impronta: non tocca
/// `dirty`/`updated_at`/`content`, non genera traffico di sync e
/// l'interruzione (chiusura app inclusa) è innocua, si riprende dal
/// checkpoint persistito.
///
/// Stesso modello di `sessionPersistenceProvider`: provider void attivato
/// una sola volta in `ScriptaApp.build`, nessun valore prodotto, nessuna
/// ricostruzione dell'app.
final noteHashVerificationProvider = Provider<void>((ref) {
  final controller = _NoteHashVerificationController(ref);
  ref.onDispose(controller.dispose);
  controller.start();
});

/// Tick normale durante una passata: lento, il controllo è manutenzione.
const Duration noteHashTickInterval = Duration(seconds: 25);

/// Tick di backfill: quando un blocco ripara impronte mancanti/stantie
/// (tipico primo avvio dopo la migrazione) i blocchi si susseguono più
/// spesso, ma il tetto per blocco (conteggio e tempo di hash) non cambia.
const Duration noteHashBackfillTickInterval = Duration(seconds: 2);

/// Inattività minima dell'utente prima di un blocco. L'attività è quella
/// segnalata da [noteMutationEventsProvider] (mutazioni esplicite) e da
/// [noteActivityEventsProvider] (scrittura editor, creazione,
/// spostamento: canale dedicato che non sveglia la sync).
const Duration noteHashIdleWindow = Duration(seconds: 60);

/// Ricontrollo massimo quando la prossima passata è dovuta tra giorni:
/// l'app potrebbe restare aperta oltre la scadenza.
const Duration noteHashNotDueRecheckCap = Duration(minutes: 30);

/// Ritardo del prossimo tick in base all'esito dell'ultimo blocco.
Duration noteHashNextTickDelay(NoteHashBlockResult result, {DateTime? now}) {
  switch (result.status) {
    case NoteHashBlockStatus.progressed:
      return result.needsBackfill
          ? noteHashBackfillTickInterval
          : noteHashTickInterval;
    case NoteHashBlockStatus.completed:
    case NoteHashBlockStatus.paused:
      return noteHashTickInterval;
    case NoteHashBlockStatus.notDue:
      final dueAt = result.nextPassDueAt;
      if (dueAt == null) return noteHashNotDueRecheckCap;
      final remaining = dueAt.difference(now ?? DateTime.now());
      if (remaining <= Duration.zero) return noteHashTickInterval;
      return remaining < noteHashNotDueRecheckCap
          ? remaining
          : noteHashNotDueRecheckCap;
  }
}

/// Condizioni di pausa del controllo, isolate per essere verificabili:
/// si lavora solo con app in primo piano (`resumed`), utente inattivo da
/// almeno [noteHashIdleWindow] e nessuna sync in corso.
class NoteHashPauseGate {
  NoteHashPauseGate({required DateTime startedAt}) : lastActivityAt = startedAt;

  bool foreground = true;
  bool syncing = false;

  /// Ultima attività note osservata (mutazione esplicita o scrittura
  /// editor); parte dall'avvio del provider, così il primo blocco non
  /// compete mai con l'avvio dell'app.
  DateTime lastActivityAt;

  void recordActivity(DateTime now) => lastActivityAt = now;

  bool isPausedAt(DateTime now) =>
      !foreground ||
      syncing ||
      now.difference(lastActivityAt) < noteHashIdleWindow;
}

class _NoteHashVerificationController with WidgetsBindingObserver {
  _NoteHashVerificationController(this._ref)
    : _gate = NoteHashPauseGate(startedAt: DateTime.now());

  final Ref _ref;
  final NoteHashVerifier _verifier = NoteHashVerifier();
  final NoteHashPauseGate _gate;
  Timer? _timer;
  bool _running = false;
  bool _disposed = false;

  void start() {
    WidgetsBinding.instance.addObserver(this);
    _gate.foreground = _isForeground(WidgetsBinding.instance.lifecycleState);
    // isSyncing letto in sola lettura: sync_provider.dart non si tocca.
    _gate.syncing = _ref.read(syncProvider).isSyncing;
    _ref.listen<bool>(
      syncProvider.select((s) => s.isSyncing),
      (previous, next) => _gate.syncing = next,
    );
    final mutationEvents = _ref.read(noteMutationEventsProvider);
    mutationEvents.addListener(_onActivity);
    _ref.onDispose(() => mutationEvents.removeListener(_onActivity));
    // Scrittura editor/creazione/spostamento: canale dedicato, NON
    // noteMutationEvents (quello sveglierebbe la sync a ogni battitura).
    final activityEvents = _ref.read(noteActivityEventsProvider);
    activityEvents.addListener(_onActivity);
    _ref.onDispose(() => activityEvents.removeListener(_onActivity));
    _schedule(noteHashTickInterval);
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
  }

  void _onActivity() => _gate.recordActivity(DateTime.now());

  static bool _isForeground(AppLifecycleState? state) =>
      // null su piattaforme senza lifecycle (desktop): primo piano.
      state == null || state == AppLifecycleState.resumed;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _gate.foreground = _isForeground(state);
    if (_gate.foreground) {
      // Rientro in primo piano: ricontrolla presto; la finestra di
      // inattività e la pausa sync restano comunque applicate al tick.
      _schedule(noteHashTickInterval);
    }
  }

  void _schedule(Duration delay) {
    if (_disposed) return;
    _timer?.cancel();
    _timer = Timer(delay, () => unawaited(_tick()));
  }

  Future<void> _tick() async {
    if (_disposed || _running) return;
    if (_gate.isPausedAt(DateTime.now())) {
      _schedule(noteHashTickInterval);
      return;
    }
    _running = true;
    try {
      final result = await _verifier.runBlock(
        // Ricontrollata tra una nota e l'altra: se parte una sync o
        // l'utente torna attivo a metà blocco, ci si ferma subito.
        shouldPause: () => _disposed || _gate.isPausedAt(DateTime.now()),
      );
      _schedule(noteHashNextTickDelay(result));
    } catch (error) {
      // Manutenzione best-effort: un errore (DB momentaneamente non
      // disponibile, ecc.) non deve mai disturbare l'app; si riprova al
      // tick lento, dal checkpoint persistito.
      debugPrint('Controllo impronta note rimandato: $error');
      _schedule(noteHashTickInterval);
    } finally {
      _running = false;
    }
  }
}
