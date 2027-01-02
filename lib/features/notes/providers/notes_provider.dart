import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint, listEquals, mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
// Riverpod 3: StateNotifier/StateNotifierProvider sono "legacy" (spostati
// in questo import separato, non rimossi). NotesNotifier resta
// deliberatamente una StateNotifier: contiene la logica di autosave/debounce
// (_pendingNotes/flushPendingSaves) critica per la correttezza della sync, ed
// è istanziata direttamente (senza ProviderContainer) dai test unitari in
// test/notes_provider_move_test.dart — comportamento che la nuova API
// Notifier non supporta (richiede sempre un container). Riscriverla come
// Notifier/AsyncNotifier è un passo di modernizzazione ulteriore possibile,
// ma va fatto insieme a un riadattamento dei test verso
// ProviderContainer(overrides: [...]) per non perdere copertura.
import 'package:flutter_riverpod/legacy.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/database/notes_dao.dart';
import '../../../core/events/note_activity_events.dart';
import '../../../core/events/note_mutation_events.dart';
import '../../../core/services/session_state_service.dart';
import '../../../core/utils/natural_compare.dart';
import '../../../core/utils/perf_marks.dart';
import '../../workspace/providers/folder_scope_provider.dart';
import '../models/note_model.dart';

/// Nota da inserire in blocco durante un'importazione. I campi opzionali
/// arrivano dal manifest dei backup: senza manifest valgono i default
/// (data/ordine di importazione, nessun metadato).
class ImportedNote {
  final String title;
  final String content;
  final String? folderId;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final bool isFavorite;
  final bool isPinned;
  final int? orderIndex;

  const ImportedNote({
    required this.title,
    required this.content,
    required this.folderId,
    this.createdAt,
    this.updatedAt,
    this.isFavorite = false,
    this.isPinned = false,
    this.orderIndex,
  });
}

class NotesState {
  final List<NoteModel> notes;
  final String searchQuery;
  final String? activeNoteId;
  final NoteSortOrder sortOrder;

  /// Errore dell'ultima scrittura locale non riuscita; `null` se non ce ne
  /// sono in sospeso. La UI mostra un banner non bloccante e il notifier
  /// ritenta da solo con backoff.
  final String? lastWriteError;

  bool get hasPendingWriteError => lastWriteError != null;

  const NotesState({
    this.notes = const [],
    this.searchQuery = '',
    this.activeNoteId,
    this.sortOrder = NoteSortOrder.updatedDesc,
    this.lastWriteError,
  });

  NotesState copyWith({
    List<NoteModel>? notes,
    String? searchQuery,
    String? Function()? activeNoteId,
    NoteSortOrder? sortOrder,
    String? Function()? lastWriteError,
  }) {
    return NotesState(
      notes: notes ?? this.notes,
      searchQuery: searchQuery ?? this.searchQuery,
      activeNoteId: activeNoteId != null ? activeNoteId() : this.activeNoteId,
      sortOrder: sortOrder ?? this.sortOrder,
      lastWriteError: lastWriteError != null
          ? lastWriteError()
          : this.lastWriteError,
    );
  }

  // Uguaglianza per valore (vedi motivazione analoga in `SyncConfig` e
  // `FolderState`). `notes` è confrontata per riferimento: `copyWith` senza
  // passare `notes` mantiene automaticamente lo stesso riferimento di
  // lista, quindi la comparazione per riferimento è già corretta per il
  // caso comune (es. `selectNote`, `setSearchQuery`) senza il costo di un
  // confronto elemento-per-elemento su liste di note potenzialmente grandi.
  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is NotesState &&
        identical(other.notes, notes) &&
        other.searchQuery == searchQuery &&
        other.activeNoteId == activeNoteId &&
        other.sortOrder == sortOrder &&
        other.lastWriteError == lastWriteError;
  }

  @override
  int get hashCode => Object.hash(
    identityHashCode(notes),
    searchQuery,
    activeNoteId,
    sortOrder,
    lastWriteError,
  );
}

/// Gestisce l'elenco delle note sopra il database locale SQLite ([NotesDao]).
///
/// PRINCIPI ARCHITETTURALI:
///  - Nessuna dipendenza da percorsi: creare, modificare, spostare o
///    cancellare una nota sono sempre operazioni per ID (`UPDATE ... WHERE
///    id = ?`), mai un rename/riscrittura di file.
///  - Zero seeding: al primo avvio, se il database locale è vuoto, l'elenco
///    resta semplicemente vuoto (la UI mostra già un pannello "Nessuna nota,
///    creane una" per questo caso, vedi note_editor_pane.dart). Nessuna nota
///    di benvenuto fittizia viene MAI scritta nel database, quindi non può
///    mai essere spinta per errore sul server durante la prima sync.
///  - "Tutte le note" e "note per cartella" sono entrambe derivate dalla
///    STESSA lista in memoria (`state.notes`, rispecchio 1:1 delle righe
///    attive del DB): la seconda è un filtro `where folder_id == X` della
///    prima, applicato da [filteredNotesProvider] — mai una query separata.
class NotesNotifier extends StateNotifier<NotesState> {
  final NotesDao _dao;
  final _uuid = const Uuid();

  /// STAB-05: generazione monotona di stato+scritture. Incrementata a ogni
  /// cambio della lista note e a inizio/fine di ogni scrittura tracciata:
  /// refresh/applyRemote la confrontano prima/dopo la lettura DB e, se è
  /// cambiata, la fotografia letta è vecchia e va riletta invece di essere
  /// applicata sopra una scrittura appena partita.
  int _generation = 0;

  @override
  set state(NotesState value) {
    if (!identical(value.notes, super.state.notes)) _generation++;
    super.state = value;
  }

  /// Nota che era aperta nell'ultima sessione (vedi [sessionSnapshotProvider]),
  /// da riaprire al primo caricamento da DB. Si consuma UNA volta in
  /// [_loadFromDb] e poi resta `null`: è solo un riferimento da validare (la
  /// nota potrebbe essere stata cancellata nel frattempo), non uno stato.
  ///
  /// Volutamente NON messa in `state.activeNoteId` fin dal costruttore: finché
  /// la lista `notes` è vuota, un id attivo farebbe mostrare all'editor un
  /// campo di testo vuoto e modificabile per una nota non ancora caricata. Così
  /// il primo `activeNoteId` non nullo arriva insieme alle note.
  String? _restoreActiveNoteId;

  // ---------------------------------------------------------------------
  // Ordinamento PER VISTA
  // ---------------------------------------------------------------------
  // Ogni vista ("Tutte le note" e ciascuna cartella) ha il PROPRIO criterio
  // di ordinamento e, per le cartelle, il proprio ordine manuale. `state.notes`
  // e `state.sortOrder` rispecchiano sempre la vista corrente ([_scope]);
  // cambiando cartella si ricalcolano con le impostazioni di quella vista
  // (vedi [setScope]).
  //
  //  - "Tutte le note": l'ordine manuale usa `order_index` (sincronizzato).
  //  - Cartella: l'ordine manuale è un elenco di id locale a quella cartella
  //    (SharedPreferences), quindi riordinare lì NON tocca le altre viste né
  //    `updated_at`. Le note non presenti nell'elenco (nuove, spostate o
  //    importate) compaiono in cima.
  static const String _allScope = 'all';
  String _scope = _allScope;
  NoteSortOrder _defaultSort = NoteSortOrder.updatedDesc;
  final Map<String, NoteSortOrder> _sortModes = <String, NoteSortOrder>{};
  final Map<String, List<String>> _folderCustomOrders =
      <String, List<String>>{};

  NoteSortOrder _sortFor(String scope) => _sortModes[scope] ?? _defaultSort;

  static NoteSortOrder? _parseSort(String? name) {
    if (name == null) return null;
    for (final v in NoteSortOrder.values) {
      if (v.name == name) return v;
    }
    return null;
  }

  /// Cambia la vista corrente (null = "Tutte le note", altrimenti l'id della
  /// cartella selezionata) e riordina la lista secondo le impostazioni PROPRIE
  /// di quella vista.
  void setScope(String? folderId) {
    final key = folderId ?? _allScope;
    if (key == _scope) return;
    flushPendingSavesInBackground();
    _scope = key;
    final order = _sortFor(key);
    state = state.copyWith(notes: _sort(state.notes, order), sortOrder: order);
  }

  Future<void> _persistSortModes() async {
    // DATA-14: mai fallimenti silenziosi — i chiamanti fire-and-forget non
    // devono produrre eccezioni async non gestite né perdere l'errore.
    try {
      final prefs = await SharedPreferences.getInstance();
      final ok = await prefs.setString(
        AppConstants.prefSortModeByScope,
        jsonEncode({for (final e in _sortModes.entries) e.key: e.value.name}),
      );
      if (!ok) throw StateError('Ordinamento non salvato');
    } catch (e, st) {
      debugPrint('NotesNotifier: salvataggio ordinamenti fallito: $e\n$st');
      _markWriteError(e);
    }
  }

  Future<void> _persistFolderOrders() async {
    final alive = state.notes.map((n) => n.id).toSet();
    // Si scartano gli id di note non più esistenti, così l'elenco non cresce
    // indefinitamente.
    final cleaned = <String, List<String>>{
      for (final e in _folderCustomOrders.entries)
        e.key: e.value.where(alive.contains).toList(),
    };
    try {
      final prefs = await SharedPreferences.getInstance();
      final ok = await prefs.setString(
        AppConstants.prefCustomOrderByScope,
        jsonEncode(cleaned),
      );
      if (!ok) throw StateError('Ordine cartella non salvato');
    } catch (e, st) {
      debugPrint('NotesNotifier: salvataggio ordini cartella fallito: $e\n$st');
      _markWriteError(e);
    }
  }

  /// Blob di posizionamento delle note per la sync: criteri di ordinamento per
  /// vista e ordini manuali delle cartelle. Gli id di note non più attive
  /// vengono scartati, così il blob non cresce con i tombstone.
  Map<String, dynamic> exportOrdering() {
    final alive = state.notes.map((n) => n.id).toSet();
    return {
      'sort_modes': {for (final e in _sortModes.entries) e.key: e.value.name},
      'folder_orders': {
        for (final e in _folderCustomOrders.entries)
          e.key: e.value.where(alive.contains).toList(),
      },
    };
  }

  /// Applica il blob di posizionamento ricevuto dal server. Restituisce true
  /// se qualcosa è cambiato rispetto allo stato locale.
  Future<bool> applyOrdering(Map<String, dynamic> data) async {
    final modes = <String, NoteSortOrder>{};
    final rawModes = data['sort_modes'];
    if (rawModes is Map) {
      rawModes.forEach((key, value) {
        if (key is! String || value is! String) return;
        final parsed = _parseSort(value);
        if (parsed != null) modes[key] = parsed;
      });
    }
    final orders = <String, List<String>>{};
    final rawOrders = data['folder_orders'];
    if (rawOrders is Map) {
      rawOrders.forEach((key, value) {
        if (key is! String || value is! List) return;
        orders[key] = value.whereType<String>().toList();
      });
    }

    final changed =
        !mapEquals(_sortModes, modes) ||
        _folderCustomOrders.length != orders.length ||
        orders.entries.any(
          (e) => !listEquals(_folderCustomOrders[e.key], e.value),
        );
    _sortModes
      ..clear()
      ..addAll(modes);
    _folderCustomOrders
      ..clear()
      ..addAll(orders);
    await _persistSortModes();
    await _persistFolderOrders();
    if (mounted) {
      final order = _sortFor(_scope);
      state = state.copyWith(
        notes: _sort(state.notes, order),
        sortOrder: order,
      );
    }
    return changed;
  }

  /// Azzera i dati di posizionamento delle note (usato dal reset account e
  /// dal cambio account).
  Future<void> clearOrdering() => applyOrdering(const {});

  /// Note con modifiche testuali non ancora scritte su SQLite, catturate al
  /// momento della battitura (vedi [_debouncedPersist]), indicizzate per id.
  ///
  /// DATA-15: era un singolo slot — un secondo aggiornamento programmatico
  /// entro il debounce sovrascriveva il pending precedente senza scriverlo.
  /// Ora ogni nota ha il suo pending e il suo timer.
  ///
  /// Vanno tracciati gli oggetti nota, non gli id ricavati da
  /// `state.activeNoteId`: `flushPendingSaves()` può essere chiamato da
  /// trigger esterni (sync, lifecycle, inattività) quando `activeNoteId`
  /// è `null` o punta a un'altra nota, e in quel caso l'upsert scriverebbe
  /// la nota sbagliata (o niente), lasciando la modifica pendente invisibile
  /// a `listDirtySince`.
  final Map<String, NoteModel> _pendingNotes = <String, NoteModel>{};
  final Map<String, Timer> _saveDebounceTimers = <String, Timer>{};

  /// Versione da cui ciascun pending è derivato (la nota com'era prima della
  /// prima battitura non ancora persistita). DATA-03: al momento della
  /// scrittura si rilegge la riga DB e la si confronta con questa base — se
  /// nel frattempo è arrivata una versione remota diversa, il pending non la
  /// sovrascrive in silenzio (vedi [_persistPendingNote]).
  final Map<String, NoteModel> _pendingBases = <String, NoteModel>{};

  /// STAB-05: refresh/applyRemote rinviati perché lo stato continuava a
  /// cambiare durante le letture. Invece di rinunciare in silenzio dopo N
  /// tentativi, si riprogramma un tentativo differito (coalescente).
  Timer? _deferredRefreshTimer;
  bool _deferredFullRefresh = false;
  final Set<String> _deferredApplyIds = <String>{};

  /// Riferimento alla scrittura più recente avviata (dal debounce naturale
  /// o da un flush esplicito), cosicché un flush concorrente possa
  /// attendere una scrittura già in corso invece di limitarsi a controllare
  /// se un timer esiste ancora.
  Future<void>? _pendingWrite;

  /// Tutte le scritture su SQLite avviate dallo stato locale e non ancora
  /// completate. [refreshFromDb] le attende prima di rileggere il DB: senza
  /// questo, una lettura avviata PRIMA di una scrittura locale (es. un
  /// riordino fatto mentre una sync è in corso) restituiva la versione
  /// vecchia e la sovrascriveva allo stato in memoria, facendo "tornare
  /// indietro" la nota appena spostata.
  final Set<Future<void>> _inflightWrites = <Future<void>>{};

  bool _initialLoadComplete = false;
  bool _initialLoadFailed = false;

  /// Note la cui ultima scrittura è fallita, indicizzate per id: un nuovo
  /// salvataggio della stessa nota sostituisce la versione vecchia, così il
  /// retry non può riscrivere contenuto superato.
  final Map<String, NoteModel> _failedNotes = <String, NoteModel>{};

  /// Base (vedi [_pendingBases]) delle scritture fallite, per applicare lo
  /// stesso controllo anti-sovrascrittura anche al retry.
  final Map<String, NoteModel> _failedBases = <String, NoteModel>{};

  /// Vero quando l'ultimo [NotesState.lastWriteError] è l'avviso di una copia
  /// di conflitto creata: non va cancellato dal successo della scrittura che
  /// lo ha generato, ma solo riconosciuto dall'utente (retry del banner).
  bool _conflictNotice = false;
  Timer? _writeRetryTimer;
  int _writeRetryAttempt = 0;

  final int maxWriteRetries;
  final Duration writeRetryBase;

  /// Chiamato dopo che una mutazione esplicita (pin, preferito, metadati,
  /// cancellazione, duplicazione) è stata scritta con successo. Il dominio
  /// note non conosce il consumatore: `notesProvider` lo collega al canale
  /// neutro che la sync ascolta.
  final void Function()? onMutationCommitted;

  /// Chiamato a ogni attività dell'utente sulle note che
  /// [onMutationCommitted] non copre: scrittura nell'editor
  /// ([updateNote]), [createNote], [moveNote]. Serve solo a rimandare la
  /// manutenzione in background (controllo impronta): NON deve svegliare
  /// la sync, per questo è un canale separato da [onMutationCommitted].
  final void Function()? onNoteActivity;

  /// Vero quando il primo caricamento dal DB è terminato. Usato anche
  /// dall'export, che deve attendere lo stato confermato (DATA-07).
  bool get initialLoadComplete => _initialLoadComplete;

  /// Vero se il primo caricamento è terminato CON ERRORE: lo stato in
  /// memoria può essere vuoto/parziale e non va dichiarato «caricato»
  /// (es. l'export deve fermarsi, review-02 P2-6).
  bool get initialLoadFailed => _initialLoadFailed;

  void _markWriteError(Object error) {
    if (!mounted) return;
    final message = error.toString();
    if (state.lastWriteError == message) return;
    state = state.copyWith(lastWriteError: () => message);
  }

  void _clearWriteError({bool force = false}) {
    if (_conflictNotice && !force) return;
    _conflictNotice = false;
    if (!mounted || state.lastWriteError == null) return;
    state = state.copyWith(lastWriteError: () => null);
  }

  void _onNoteWriteSucceeded(String noteId) {
    _failedNotes.remove(noteId);
    _failedBases.remove(noteId);
    if (_failedNotes.isEmpty && _pendingNotes.isEmpty) {
      _writeRetryAttempt = 0;
      _clearWriteError();
    }
  }

  void _onNoteWriteFailed(
    NoteModel note,
    Object error,
    StackTrace stackTrace, {
    bool scheduleRetry = true,
    NoteModel? base,
  }) {
    _failedNotes[note.id] = note;
    if (base != null) _failedBases[note.id] = base;
    _markWriteError(error);
    if (scheduleRetry) _scheduleWriteRetry();
  }

  /// DATA-14: un batch (riordino/ordine manuale) fallito alimenta lo stesso
  /// banner/retry delle altre scritture, invece di sparire in un log. Le note
  /// con un pending più recente non vengono registrate: scriverà il pending.
  void _onBatchWriteFailed(
    List<NoteModel> changed,
    Object error,
    StackTrace stackTrace,
  ) {
    for (final note in changed) {
      if (_pendingNotes.containsKey(note.id)) continue;
      _failedNotes[note.id] = note;
    }
    _markWriteError(error);
    _scheduleWriteRetry();
  }

  void _scheduleWriteRetry() {
    if (!mounted || _writeRetryTimer?.isActive == true) return;
    // Oltre il limite non si riprogramma: il banner resta visibile e il
    // retry manuale (banner o flush) ha comunque un tentativo immediato.
    if (_writeRetryAttempt >= maxWriteRetries) return;
    final delay = writeRetryBase * (1 << _writeRetryAttempt);
    _writeRetryAttempt++;
    _writeRetryTimer = Timer(delay, () {
      _writeRetryTimer = null;
      unawaited(retryFailedWrites());
    });
  }

  /// Ritenta subito le scritture fallite (usato dal banner e dai test).
  /// [resetRetries] riapre il budget automatico dopo un tentativo manuale.
  Future<void> retryFailedWrites({bool resetRetries = false}) async {
    if (resetRetries) _writeRetryAttempt = 0;
    _writeRetryTimer?.cancel();
    _writeRetryTimer = null;
    if (!mounted || _failedNotes.isEmpty) {
      _writeRetryAttempt = 0;
      _clearWriteError(force: true);
      return;
    }

    for (final entry in _failedNotes.entries.toList()) {
      if (!mounted) return;
      // Una nuova modifica della stessa nota è già in attesa del debounce:
      // scriverà la versione più recente, non questa.
      if (_pendingNotes.containsKey(entry.key)) continue;
      // Nel frattempo un altro salvataggio può aver risolto o sostituito la
      // voce: in quel caso non riscrivere la fotografia vecchia.
      if (_failedNotes[entry.key] != entry.value) continue;
      _failedNotes.remove(entry.key);
      final base = _failedBases.remove(entry.key);
      try {
        await _trackPersist(
          () => _persistPendingNote(entry.value, base: base),
          rethrowOnError: true,
        );
        // La scrittura è arrivata su disco solo ora: la mutazione va
        // notificata anche quando il primo tentativo era fallito.
        _notifyMutationCommitted();
      } catch (e, st) {
        debugPrint('NotesNotifier: retry scrittura fallito: $e\n$st');
        _failedNotes[entry.key] = entry.value;
        if (base != null) _failedBases[entry.key] = base;
      }
    }

    if (!mounted) return;
    if (_failedNotes.isEmpty) {
      _writeRetryAttempt = 0;
      // Se il retry ha creato una copia di conflitto, il suo avviso non va
      // cancellato dal successo della scrittura che lo ha generato.
      if (_pendingNotes.isEmpty) {
        _clearWriteError(force: !_conflictNotice);
      }
    } else {
      _scheduleWriteRetry();
    }
  }

  /// Esegue [op] tracciandola in [_inflightWrites]. Il Future restituito non
  /// fallisce mai: un errore di I/O viene loggato invece di diventare
  /// un'eccezione asincrona non gestita.
  Future<void> _persist(
    Future<void> Function() op, {
    void Function()? onSuccess,
    void Function(Object error, StackTrace stackTrace)? onError,
  }) => _trackPersist(
    op,
    rethrowOnError: false,
    onSuccess: onSuccess,
    onError: onError,
  );

  /// Variante per le scritture che il chiamante DEVE poter verificare
  /// (import, flush prima della sync): l'errore viene propagato, così non si
  /// mostra un successo per dati che non sono finiti su SQLite.
  Future<void> _persistStrict(Future<void> Function() op) =>
      _trackPersist(op, rethrowOnError: true);

  Future<void> _trackPersist(
    Future<void> Function() op, {
    required bool rethrowOnError,
    void Function()? onSuccess,
    void Function(Object error, StackTrace stackTrace)? onError,
  }) {
    // STAB-05: una scrittura che parte (anche senza toccare la lista, es.
    // autosave da debounce) invalida qualunque fotografia DB in lettura.
    _generation++;
    final Future<void> f = () async {
      try {
        await op();
        onSuccess?.call();
      } catch (e, st) {
        debugPrint('NotesNotifier: scrittura su SQLite fallita: $e\n$st');
        onError?.call(e, st);
        if (rethrowOnError) rethrow;
      } finally {
        _generation++;
      }
    }();
    _inflightWrites.add(f);
    unawaited(
      f.then(
        (_) => _inflightWrites.remove(f),
        onError: (_) => _inflightWrites.remove(f),
      ),
    );
    return f;
  }

  /// [writeRetryBase]/[maxWriteRetries]: politica di retry automatico delle
  /// scritture fallite. Parametrizzati per i test, che non devono attendere
  /// secondi reali per verificare il limite.
  NotesNotifier({
    NotesDao? dao,
    String? initialActiveNoteId,
    this.writeRetryBase = const Duration(milliseconds: 250),
    this.maxWriteRetries = 4,
    this.onMutationCommitted,
    this.onNoteActivity,
  }) : _dao = dao ?? NotesDao(),
       _restoreActiveNoteId = initialActiveNoteId,
       super(const NotesState()) {
    _runInitialLoad();
  }

  void _notifyMutationCommitted() => onMutationCommitted?.call();

  void _notifyNoteActivity() => onNoteActivity?.call();

  Future<void> _runInitialLoad() async {
    try {
      await PerfMarks.timeAsync('notes.load', _loadFromDb);
    } catch (e, st) {
      // Niente eccezione async non gestita e niente falso «caricato»:
      // chi dipende dallo stato completo (export) controlla il flag.
      _initialLoadFailed = true;
      debugPrint('NotesNotifier: caricamento iniziale fallito: $e\n$st');
      _markWriteError(e);
    } finally {
      _initialLoadComplete = true;
    }
  }

  @override
  void dispose() {
    // dispose() non può essere async: qui il flush resta best-effort
    // (fire-and-forget) perché non c'è più alcun chiamante che possa
    // attenderlo in modo sensato. Tutti gli altri chiamanti "vivi"
    // (in particolare SyncNotifier.triggerSync) DEVONO invece attendere
    // realmente il Future restituito da flushPendingSaves, altrimenti la
    // sync rischia di leggere il database PRIMA che questa scrittura sia
    // stata effettivamente committata (vedi flushPendingSaves).
    _writeRetryTimer?.cancel();
    _writeRetryTimer = null;
    _deferredRefreshTimer?.cancel();
    _deferredRefreshTimer = null;
    flushPendingSavesInBackground();
    super.dispose();
  }

  Future<void> _loadFromDb({int attempt = 0}) async {
    final before = state.notes;
    final rows = await _dao.getActive();
    if (!mounted) return;
    final loaded = rows.map(NoteModel.fromRow).toList();

    // Una nota creata mentre la lettura iniziale era in corso vive solo nello
    // stato: senza questo merge la lettura la cancellerebbe appena finita.
    final activeBeforeLoad = state.activeNoteId;
    final loadedIds = loaded.map((n) => n.id).toSet();
    loaded.addAll(state.notes.where((n) => !loadedIds.contains(n.id)));
    // STAB-01: pending/scritture fallite vincono sulla fotografia DB anche
    // al primo caricamento.
    final unconfirmed = _unconfirmedNotes;
    for (var i = 0; i < loaded.length; i++) {
      final local = unconfirmed[loaded[i].id];
      if (local != null) loaded[i] = local;
    }

    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;

    // Valore globale delle versioni precedenti: resta solo come ripiego per le
    // viste che non hanno ancora un ordinamento proprio.
    _defaultSort =
        _parseSort(prefs.getString(AppConstants.prefSortMode)) ??
        NoteSortOrder.updatedDesc;

    final rawModes = prefs.getString(AppConstants.prefSortModeByScope);
    if (rawModes != null) {
      try {
        final decoded = jsonDecode(rawModes);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            final parsed = _parseSort(v is String ? v : null);
            // Non sovrascrive scelte fatte mentre il caricamento era in corso.
            if (parsed != null) {
              _sortModes.putIfAbsent(k as String, () => parsed);
            }
          });
        }
      } catch (e) {
        debugPrint('NotesNotifier: ordinamenti per vista non leggibili: $e');
      }
    }
    final rawOrders = prefs.getString(AppConstants.prefCustomOrderByScope);
    if (rawOrders != null) {
      try {
        final decoded = jsonDecode(rawOrders);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (v is List) {
              _folderCustomOrders.putIfAbsent(
                k as String,
                () => v.whereType<String>().toList(),
              );
            }
          });
        }
      } catch (e) {
        debugPrint(
          'NotesNotifier: ordini manuali per cartella non leggibili: $e',
        );
      }
    }

    // Se durante la lettura lo stato è cambiato (creazione, cancellazione,
    // cascade, sync) questa fotografia del DB è obsoleta: rileggerla evita di
    // resuscitare note appena cancellate o di perdere quelle appena create.
    if (!identical(state.notes, before) && attempt < 2) {
      return _loadFromDb(attempt: attempt + 1);
    }

    final sortOrder = _sortFor(_scope);
    // Si ordina UNA sola volta, con l'ordinamento della vista corrente. BUG
    // CORRETTO: la nota attiva iniziale veniva presa dalla lista ordinata con
    // l'ordine di DEFAULT (ultima modifica) invece che da quella mostrata.
    final sorted = _sort(loaded, sortOrder);

    // Ripresa della sessione: si riapre la nota dell'ultima volta, se esiste
    // ancora fra quelle attive; altrimenti (prima installazione, nota
    // cancellata altrove, DB vuoto) si ripiega sulla prima della lista, come
    // sempre.
    final restoreId = _restoreActiveNoteId;
    _restoreActiveNoteId = null;
    final restoredStillExists =
        restoreId != null && sorted.any((n) => n.id == restoreId);
    final loadedActiveStillExists =
        activeBeforeLoad != null && sorted.any((n) => n.id == activeBeforeLoad);
    final String? initialActiveId = loadedActiveStillExists
        ? activeBeforeLoad
        : (restoredStillExists
              ? restoreId
              : (sorted.isNotEmpty ? sorted.first.id : null));

    state = state.copyWith(
      notes: sorted,
      activeNoteId: () => initialActiveId,
      sortOrder: sortOrder,
    );
  }

  /// Attende le scritture in corso senza propagarne gli errori: una scrittura
  /// fallita ha già il proprio percorso di retry/banner e non deve impedire
  /// una lettura o un refresh indipendente.
  ///
  /// STAB-05: drain in LOOP, non sullo snapshot iniziale — una scrittura
  /// partita mentre si attendevano le precedenti (es. il debounce che scatta
  /// durante la lettura) deve essere attesa anch'essa, altrimenti la lettura
  /// può restituire la riga precedente e applicarla sopra il testo appena
  /// salvato, quando ormai nessun pending lo protegge più.
  Future<void> _drainInflightWrites() async {
    while (_inflightWrites.isNotEmpty) {
      for (final write in List<Future<void>>.of(_inflightWrites)) {
        try {
          await write;
        } catch (_) {
          // Già registrato da _trackPersist/onError: qui interessa solo
          // l'ordinamento, non l'esito.
        }
      }
    }
  }

  /// Versioni locali non ancora confermate su DB (pending in debounce o
  /// scritture fallite in attesa di retry): in UI vincono SEMPRE sulla
  /// fotografia DB, indipendentemente da `updatedAt` (STAB-01/DATA-03). Un
  /// remoto con orologio avanti non deve far sparire dallo schermo il testo
  /// che l'utente sta digitando; il conflitto si risolve alla scrittura
  /// (copia di conflitto, vedi [_persistPendingNote]) o alla sync (DATA-02),
  /// mai cancellando in silenzio la copia locale.
  Map<String, NoteModel> get _unconfirmedNotes => {
    ..._failedNotes,
    ..._pendingNotes,
  };

  /// STAB-05: invece di rinunciare in silenzio dopo i tentativi, riprogramma
  /// un refresh differito e coalescente. Il chiamante (sync) non deve credere
  /// che l'applicazione sia riuscita mentre la UI resta stale per sempre.
  void _scheduleDeferredRefresh({bool full = false, Set<String>? applyIds}) {
    if (!mounted) return;
    if (full) _deferredFullRefresh = true;
    if (applyIds != null) _deferredApplyIds.addAll(applyIds);
    if (_deferredRefreshTimer?.isActive == true) return;
    _deferredRefreshTimer = Timer(const Duration(milliseconds: 300), () {
      _deferredRefreshTimer = null;
      if (!mounted) return;
      final doFull = _deferredFullRefresh;
      final ids = Set<String>.of(_deferredApplyIds);
      _deferredFullRefresh = false;
      _deferredApplyIds.clear();
      if (doFull) {
        unawaited(refreshFromDb());
      } else if (ids.isNotEmpty) {
        unawaited(applyRemoteChanges(ids));
      }
    });
  }

  /// DATA-02: se un refresh fa comparire una copia di conflitto creata dal
  /// DAO durante la pull, l'utente va avvisato (banner), non deve scoprirla
  /// per caso in lista.
  void _noticeNewConflictCopies(
    List<NoteModel> previous,
    List<NoteModel> next,
  ) {
    final previousIds = previous.map((n) => n.id).toSet();
    final appeared = next.any(
      (n) => !previousIds.contains(n.id) && n.title.contains(' (conflitto '),
    );
    if (!appeared) return;
    _conflictNotice = true;
    _markWriteError(
      'Conflitto di sincronizzazione: una versione è stata salvata come '
      'copia "(conflitto)" nella lista.',
    );
  }

  /// Rilegge dal database solo le note toccate da una sync, sostituendole o
  /// rimuovendole dallo stato in memoria senza ricaricare l'intero archivio.
  Future<void> applyRemoteChanges(Iterable<String> changedIds) async {
    final ids = changedIds.toSet();
    if (ids.isEmpty) return;

    for (var attempt = 0; attempt < 5; attempt++) {
      await _drainInflightWrites();
      if (!mounted) return;

      final generation = _generation;
      final rows = await _dao.getByIds(ids);
      if (!mounted) return;
      // STAB-05: stato o scritture cambiati durante la lettura (incluso un
      // autosave partito senza toccare la lista): fotografia vecchia, rileggi.
      if (_generation != generation) continue;

      final replacements = <String, NoteModel>{
        for (final row in rows)
          if (!row.isDeleted) row.id: NoteModel.fromRow(row),
      };
      final unconfirmed = _unconfirmedNotes;
      NoteModel preferLocal(NoteModel fresh) => unconfirmed[fresh.id] ?? fresh;

      final notes = <NoteModel>[];
      for (final note in state.notes) {
        if (!ids.contains(note.id)) {
          notes.add(note);
          continue;
        }
        final fresh = replacements.remove(note.id);
        if (fresh != null) {
          notes.add(preferLocal(fresh));
        } else if (unconfirmed.containsKey(note.id)) {
          // Remoto cancellato/assente ma testo locale non confermato: la nota
          // resta visibile finché la scrittura non risolve il conflitto.
          notes.add(unconfirmed[note.id]!);
        }
      }
      for (final fresh in replacements.values) {
        notes.add(preferLocal(fresh));
      }

      final sorted = _sort(notes, state.sortOrder);
      final activeStillExists = sorted.any((n) => n.id == state.activeNoteId);
      final previousNotes = state.notes;
      state = state.copyWith(
        notes: sorted,
        activeNoteId: () => activeStillExists
            ? state.activeNoteId
            : (sorted.isNotEmpty ? sorted.first.id : null),
      );
      _noticeNewConflictCopies(previousNotes, sorted);
      return;
    }
    // Stato modificato di continuo: niente rinuncia silenziosa (STAB-05).
    _scheduleDeferredRefresh(applyIds: ids);
  }

  /// Ricarica l'elenco note dal database locale, preservando la nota
  /// attualmente attiva se ancora presente. Usato dopo una sync (per
  /// riflettere le modifiche remote appena applicate al DB) e dopo una
  /// cascade di cancellazione di una cartella (vedi FolderNotifier.deleteFolder).
  Future<void> refreshFromDb() async {
    // Se durante la lettura l'utente ha modificato la lista o è partita una
    // scrittura, il risultato letto è già obsoleto e applicarlo annullerebbe
    // la modifica appena fatta: si rilegge (STAB-05).
    for (var attempt = 0; attempt < 5; attempt++) {
      await _drainInflightWrites();
      if (!mounted) return;
      final generation = _generation;
      final rows = await _dao.getActive();
      if (!mounted) return;
      if (_generation != generation) continue;

      var notes = rows.map(NoteModel.fromRow).toList();

      // Testo ancora in debounce o scrittura fallita: esiste solo in memoria
      // e vince sempre sulla fotografia DB (STAB-01), anche se un remoto con
      // timestamp più alto è già stato applicato al DB.
      final unconfirmed = _unconfirmedNotes;
      if (unconfirmed.isNotEmpty) {
        final seen = <String>{};
        notes = [
          for (final note in notes)
            if (unconfirmed.containsKey(note.id))
              () {
                seen.add(note.id);
                return unconfirmed[note.id]!;
              }()
            else
              note,
        ];
        for (final entry in unconfirmed.entries) {
          if (!seen.contains(entry.key)) notes.add(entry.value);
        }
      }

      notes = _sort(notes, state.sortOrder);
      final activeStillExists = notes.any((n) => n.id == state.activeNoteId);
      final previousNotes = state.notes;
      state = state.copyWith(
        notes: notes,
        activeNoteId: () => activeStillExists
            ? state.activeNoteId
            : (notes.isNotEmpty ? notes.first.id : null),
      );
      _noticeNewConflictCopies(previousNotes, notes);
      return;
    }
    // Stato modificato di continuo durante tutti i tentativi: non si applica
    // una fotografia vecchia, ma si riprogramma il refresh (STAB-05) invece
    // di affidarsi a un prossimo trigger che potrebbe non arrivare.
    _scheduleDeferredRefresh(full: true);
  }

  /// Cancella il debounce di autosave pendente e scrive IMMEDIATAMENTE (e in
  /// modo realmente atteso) l'ultima versione della nota con modifiche non
  /// ancora salvate su SQLite.
  ///
  /// CRITICO (parte 1, già presente): questo metodo restituisce un
  /// `Future<void>` che i chiamanti DEVONO awaitare quando la scrittura va
  /// garantita prima di un'operazione successiva (in primis
  /// `SyncNotifier.triggerSync`, che subito dopo interroga `listDirtySince`
  /// per decidere cosa inviare al server).
  ///
  /// CRITICO (parte 2, la causa radice reale): la scrittura avviene sempre
  /// sugli oggetti [_pendingNotes] catturati esplicitamente al momento della
  /// battitura, MAI su `activeNote`/`state.activeNoteId`. Chi chiama questo
  /// metodo da fuori dal contesto dell'editor (tipicamente
  /// `SyncNotifier.triggerSync`, invocato da pulsante manuale, avvio app,
  /// lifecycle o timer di inattività) non ha alcuna garanzia su cosa sia
  /// `activeNoteId` in quel momento: potrebbe essere già `null`, oppure
  /// puntare a una nota diversa da quella che aveva davvero una modifica
  /// pendente. Derivare la nota da salvare da quello stato mutabile è
  /// esattamente ciò che permetteva alla modifica realmente in sospeso di
  /// non essere mai scritta (quindi mai vista da `listDirtySince`, quindi
  /// mai inviata al server, pur con l'`await` già corretto). Il trigger su
  /// cambio/chiusura nota risultava l'unico affidabile solo perché quel
  /// percorso (`selectNote`) flusha esplicitamente la nota giusta PRIMA di
  /// alterare `activeNoteId`, mascherando per coincidenza il difetto.
  Future<void> flushPendingSaves() async {
    for (final timer in _saveDebounceTimers.values) {
      timer.cancel();
    }
    _saveDebounceTimers.clear();

    final pending = Map<String, NoteModel>.of(_pendingNotes);
    final bases = Map<String, NoteModel>.of(_pendingBases);
    _pendingNotes.clear();
    _pendingBases.clear();

    // Le scritture già partite (creazione, riordino, metadati) devono
    // atterrare prima del pending: altrimenti una scrittura vecchia lenta
    // (es. la nota vuota di duplicateNote) potrebbe completare dopo e
    // sovrascrivere il testo appena flushato.
    await _drainInflightWrites();

    Object? firstError;
    StackTrace? firstStackTrace;
    for (final entry in pending.entries) {
      // Se nel frattempo la nota è stata cancellata (direttamente o dalla
      // cascade di una cartella), non riscriverla: sarebbe un upsert con
      // `deleted_at = NULL` che fa "risorgere" un tombstone. (I percorsi di
      // cancellazione flushano prima, quindi qui è solo una rete di sicurezza.)
      if (!state.notes.any((n) => n.id == entry.key)) continue;
      try {
        await _persistStrict(
          () => _persistPendingNote(entry.value, base: bases[entry.key]),
        );
        _onNoteWriteSucceeded(entry.key);
      } catch (e, st) {
        _onNoteWriteFailed(entry.value, e, st, base: bases[entry.key]);
        firstError ??= e;
        firstStackTrace ??= st;
      }
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }

    // Un autosave precedente può essere fallito senza che il chiamante se ne
    // sia accorto (scrittura fire-and-forget). Prima di dichiarare il flush
    // completato si ritenta subito; se il DB continua a rifiutare, l'errore
    // viene propagato a chi deve garantire la coerenza (es. la sync).
    if (_failedNotes.isNotEmpty) {
      await retryFailedWrites();
    }
    if (_failedNotes.isNotEmpty) {
      throw StateError(
        state.lastWriteError ?? 'Salvataggio locale non riuscito',
      );
    }
  }

  /// Variante fire-and-forget per i chiamanti che non possono attendere
  /// (lifecycle, cambio selezione, dispose). L'errore viene loggato qui: un
  /// `unawaited(flushPendingSaves())` lascerebbe invece un'eccezione
  /// asincrona non gestita se SQLite rifiuta la scrittura.
  void flushPendingSavesInBackground() {
    unawaited(
      flushPendingSaves().then<void>(
        (_) {},
        onError: (Object e, StackTrace st) {
          debugPrint('NotesNotifier: flush in background fallito: $e\n$st');
        },
      ),
    );
  }

  /// Prepara il notifier al cambio account: annulla l'autosave in sospeso e
  /// attende le scritture già in volo, così la cancellazione del database
  /// dell'account precedente non può essere annullata da un upsert tardivo.
  Future<void> prepareForAccountReset() async {
    for (final timer in _saveDebounceTimers.values) {
      timer.cancel();
    }
    _saveDebounceTimers.clear();
    _deferredRefreshTimer?.cancel();
    _deferredRefreshTimer = null;
    _deferredFullRefresh = false;
    _deferredApplyIds.clear();
    _writeRetryTimer?.cancel();
    _writeRetryTimer = null;
    _writeRetryAttempt = 0;
    _failedNotes.clear();
    _failedBases.clear();
    _conflictNotice = false;
    _pendingNotes.clear();
    _pendingBases.clear();
    final pendingWrite = _pendingWrite;
    if (pendingWrite != null) {
      try {
        await pendingWrite;
      } catch (_) {
        // Il reset deve procedere comunque: il DB dell'account precedente
        // viene cancellato subito dopo.
      }
    }
    await Future.wait(
      List<Future<void>>.of(_inflightWrites).map((f) => f.catchError((_) {})),
    );
    _pendingWrite = null;
    _restoreActiveNoteId = null;
    _folderCustomOrders.clear();
    state = state.copyWith(
      notes: const [],
      activeNoteId: () => null,
      searchQuery: '',
      lastWriteError: () => null,
    );
  }

  void _debouncedPersist(NoteModel note, {required NoteModel base}) {
    // La base è quella della PRIMA battitura non persistita: le battiture
    // successive derivano da una versione già pendente, non dal DB. Se la
    // scrittura precedente è fallita, la base resta quella originale su DB
    // (non la versione fallita), altrimenti il confronto creerebbe una
    // copia di conflitto spuria della vecchia versione DB.
    _pendingBases.putIfAbsent(note.id, () => _failedBases[note.id] ?? base);
    _pendingNotes[note.id] = note;
    _generation++;
    _saveDebounceTimers[note.id]?.cancel();
    _saveDebounceTimers[note.id] = Timer(const Duration(milliseconds: 500), () {
      _saveDebounceTimers.remove(note.id);
      unawaited(_flushOnePending(note.id));
    });
  }

  Future<void> _flushOnePending(String id) async {
    // Vedi flushPendingSaves: le scritture precedenti devono atterrare prima.
    await _drainInflightWrites();
    final toWrite = _pendingNotes.remove(id);
    final base = _pendingBases.remove(id);
    if (toWrite == null) return; // già flushato da un flush esplicito
    if (!state.notes.any((n) => n.id == id)) return;
    _failedNotes.remove(id);
    _failedBases.remove(id);
    _pendingWrite = _persist(
      () => _persistPendingNote(toWrite, base: base),
      onSuccess: () => _onNoteWriteSucceeded(id),
      onError: (e, st) => _onNoteWriteFailed(toWrite, e, st, base: base),
    );
  }

  static bool _sameText(NoteModel a, NoteModel b) =>
      a.title == b.title && a.content == b.content;

  static String _conflictDate(DateTime d) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} '
        '${two(d.hour)}:${two(d.minute)}';
  }

  /// Crea la copia di conflitto di [version] (nuovo UUID, stessa cartella,
  /// dirty tramite upsert) e la rende visibile in lista. Idempotente rispetto
  /// allo stato: una copia identica già presente non viene duplicata.
  Future<void> _createConflictCopy(NoteModel version) async {
    final title =
        '${version.title} (conflitto ${_conflictDate(version.updatedAt)})';
    final alreadyVisible = state.notes.any(
      (n) =>
          n.title == title &&
          n.content == version.content &&
          n.folderId == version.folderId,
    );
    if (alreadyVisible) return;
    final now = DateTime.now();
    final copy = version.copyWith(
      id: _uuid.v4(),
      title: title,
      updatedAt: now.isAfter(version.updatedAt) ? now : version.updatedAt,
    );
    await _dao.upsert(copy.toRow());
    if (mounted && !state.notes.any((n) => n.id == copy.id)) {
      state = state.copyWith(
        notes: _sort([...state.notes, copy], state.sortOrder),
      );
    }
    // TODO(l10n): messaggio fisso finché non esiste una chiave ARB dedicata;
    // il banner esistente lo mostra e la copia è già in lista, quindi il
    // conflitto non è mai silenzioso.
    _conflictNotice = true;
    _markWriteError(
      'Conflitto di sincronizzazione: una versione è stata salvata come '
      'copia "(conflitto)" nella lista.',
    );
  }

  void _replaceInState(NoteModel replacement) {
    if (!mounted) return;
    final notes = [
      for (final note in state.notes)
        if (note.id == replacement.id) replacement else note,
    ];
    state = state.copyWith(notes: _sort(notes, state.sortOrder));
  }

  void _removeNoteFromState(String id) {
    if (!mounted || !state.notes.any((n) => n.id == id)) return;
    final notes = state.notes.where((n) => n.id != id).toList();
    state = state.copyWith(
      notes: notes,
      activeNoteId: () => state.activeNoteId == id
          ? (notes.isNotEmpty ? notes.first.id : null)
          : state.activeNoteId,
    );
  }

  /// Scrive una versione pendente confrontandola con la riga DB attuale
  /// (DATA-03/STAB-01): il pending deriva da [base]; se il DB è cambiato
  /// sotto (sync remota applicata mentre si digitava), nessuna delle due
  /// versioni viene persa in silenzio.
  ///  - DB = base (solo metadati possono differire): scrive il pending
  ///    fondendo i metadati DB più recenti (cartella/ordine/pin).
  ///  - DB con lo stesso testo del pending: tiene i metadati DB, niente
  ///    riscrittura sporca di una fotografia vecchia.
  ///  - DB con testo divergente da base e pending: la versione DB viene
  ///    preservata come copia di conflitto e il pending (ciò che l'utente
  ///    sta digitando) resta la nota principale, con `updatedAt` portato
  ///    oltre quello DB: col timestamp originale, più vecchio del remoto,
  ///    il push successivo perderebbe in LWW e la versione digitata
  ///    sparirebbe al giro di sync dopo (review-02 P2-2).
  ///  - DB tombstone: la cancellazione remota vince sulla nota principale,
  ///    ma il testo pendente viene preservato come copia di conflitto.
  ///  - Senza [base] (retry di batch riordino/import, flag): non si sa da
  ///    cosa derivi la fotografia, quindi niente upsert cieco sopra un
  ///    remoto divergente — vedi [_persistWithoutBase].
  Future<void> _persistPendingNote(
    NoteModel note, {
    required NoteModel? base,
  }) async {
    if (base == null) {
      await _persistWithoutBase(note);
      return;
    }
    final row = (await _dao.getByIds([note.id])).firstOrNull;
    if (row == null) {
      await _dao.upsert(note.toRow());
      return;
    }
    if (row.isDeleted) {
      if (!_sameText(note, base)) {
        await _createConflictCopy(note);
      }
      _removeNoteFromState(note.id);
      return;
    }

    final dbNote = NoteModel.fromRow(row);
    if (_sameText(dbNote, base) && dbNote.updatedAt.isBefore(base.updatedAt)) {
      // Il DB è più VECCHIO della base da cui il pending deriva (es. uno
      // spostamento ottimistico fallito, poi l'utente ha digitato): i
      // metadati del pending sono quelli correnti, non vanno revertiti.
      await _dao.upsert(note.toRow());
      return;
    }
    if (_sameText(dbNote, base)) {
      final merged = dbNote.copyWith(
        title: note.title,
        content: note.content,
        updatedAt: note.updatedAt.isAfter(dbNote.updatedAt)
            ? note.updatedAt
            : dbNote.updatedAt,
      );
      await _dao.upsert(merged.toRow());
      // Allinea lo stato ai metadati fusi solo se l'utente non ha già
      // digitato oltre questa versione.
      final current = state.notes.where((n) => n.id == note.id).firstOrNull;
      if (current != null && _sameText(current, note)) {
        _replaceInState(merged);
      }
      return;
    }
    if (_sameText(dbNote, note)) {
      final current = state.notes.where((n) => n.id == note.id).firstOrNull;
      if (current != null && _sameText(current, note)) {
        _replaceInState(dbNote);
      }
      return;
    }

    // Testi divergenti: preserva la versione DB, poi scrivi il pending come
    // nota principale. Il suo updatedAt va portato OLTRE quello della
    // versione DB (P2-2): è la scelta esplicita «ciò che sto digitando è
    // la principale», e con il timestamp originale il push perderebbe in
    // LWW contro il remoto più recente, facendo sparire il testo digitato
    // al sync successivo (la copia esistente sarebbe quella remota).
    await _createConflictCopy(dbNote);
    final now = DateTime.now();
    final floor = dbNote.updatedAt.add(const Duration(milliseconds: 1));
    final winner = note.copyWith(
      updatedAt: note.updatedAt.isAfter(floor)
          ? note.updatedAt
          : (now.isAfter(floor) ? now : floor),
    );
    await _dao.upsert(winner.toRow());
    final current = state.notes.where((n) => n.id == note.id).firstOrNull;
    if (current != null && _sameText(current, note)) {
      _replaceInState(winner);
    }
  }

  /// Scrittura senza base nota (P2-2): retry di una fotografia fallita di
  /// cui non si conosce la versione di partenza (batch di riordino, import
  /// bulk tenuto in retry, toggle pin/preferito, creazione). Un upsert
  /// cieco potrebbe sovrascrivere una versione remota arrivata nel
  /// frattempo; qui invece si confronta con la riga DB attuale e nessuna
  /// delle due versioni viene persa:
  ///  - riga assente: è una nota nuova, si scrive com'è;
  ///  - tombstone DB: la cancellazione vince sulla principale, la
  ///    fotografia locale sopravvive come copia di conflitto;
  ///  - stesso testo: vince la versione con timestamp più recente (i
  ///    metadati dell'altra non vengono revertiti da una fotografia
  ///    vecchia);
  ///  - testi divergenti: vince in principale la versione più recente e
  ///    l'altra viene preservata come copia di conflitto. A pari
  ///    timestamp vince il DB: senza base non c'è prova che la fotografia
  ///    locale sia una modifica intenzionale più nuova.
  Future<void> _persistWithoutBase(NoteModel note) async {
    final row = (await _dao.getByIds([note.id])).firstOrNull;
    if (row == null) {
      await _dao.upsert(note.toRow());
      return;
    }
    if (row.isDeleted) {
      await _createConflictCopy(note);
      _removeNoteFromState(note.id);
      return;
    }
    final dbNote = NoteModel.fromRow(row);
    if (_sameText(dbNote, note)) {
      if (note.updatedAt.isAfter(dbNote.updatedAt)) {
        await _dao.upsert(note.toRow());
      } else {
        final current = state.notes.where((n) => n.id == note.id).firstOrNull;
        if (current != null && _sameText(current, note)) {
          _replaceInState(dbNote);
        }
      }
      return;
    }
    if (note.updatedAt.isAfter(dbNote.updatedAt)) {
      await _createConflictCopy(dbNote);
      await _dao.upsert(note.toRow());
    } else {
      await _createConflictCopy(note);
      final current = state.notes.where((n) => n.id == note.id).firstOrNull;
      if (current != null && _sameText(current, note)) {
        _replaceInState(dbNote);
      }
    }
  }

  void _saveNote(NoteModel note) {
    // Una scrittura nuova della stessa nota sostituisce l'eventuale
    // fotografia fallita: il retry non deve riscrivere testo superato.
    _failedNotes.remove(note.id);
    _failedBases.remove(note.id);
    _pendingWrite = _persist(
      () => _dao.upsert(note.toRow()),
      onSuccess: () => _onNoteWriteSucceeded(note.id),
      onError: (e, st) => _onNoteWriteFailed(note, e, st),
    );
  }

  /// Confronto per l'ordine manuale di una cartella: le note presenti
  /// nell'elenco seguono la posizione salvata; quelle assenti (nuove, spostate
  /// o importate) vanno in cima, tra loro per `order_index`.
  static int _compareByFolderPosition(
    NoteModel a,
    NoteModel b,
    Map<String, int> pos,
  ) {
    final pa = pos[a.id];
    final pb = pos[b.id];
    if (pa != null && pb != null) return pa.compareTo(pb);
    if (pa == null && pb == null) return a.orderIndex.compareTo(b.orderIndex);
    return pa == null ? -1 : 1;
  }

  List<NoteModel> _sort(List<NoteModel> list, NoteSortOrder order) {
    final sorted = List<NoteModel>.from(list);
    // Posizioni dell'ordine manuale della cartella corrente (null per "Tutte
    // le note", che usa `order_index`, e per gli altri criteri).
    Map<String, int>? folderPos;
    if (order == NoteSortOrder.custom && _scope != _allScope) {
      final ids = _folderCustomOrders[_scope] ?? const <String>[];
      folderPos = <String, int>{for (var i = 0; i < ids.length; i++) ids[i]: i};
    }
    // Ordinamento alfabetico: la chiave minuscola si calcola UNA volta per
    // nota (O(n)) invece che a ogni confronto del comparatore, dove
    // `toLowerCase()` allocava una nuova stringa O(n log n) volte.
    final Map<String, String> titleKeys =
        order == NoteSortOrder.titleAsc || order == NoteSortOrder.titleDesc
        ? <String, String>{for (final n in sorted) n.id: n.titleLower}
        : const <String, String>{};
    sorted.sort((a, b) {
      if (order != NoteSortOrder.custom) {
        if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
      }

      final int primary = switch (order) {
        NoteSortOrder.updatedDesc => b.updatedAt.compareTo(a.updatedAt),
        NoteSortOrder.updatedAsc => a.updatedAt.compareTo(b.updatedAt),
        NoteSortOrder.createdDesc => b.createdAt.compareTo(a.createdAt),
        NoteSortOrder.createdAsc => a.createdAt.compareTo(b.createdAt),
        NoteSortOrder.titleAsc => compareNaturalTitles(
          titleKeys[a.id]!,
          titleKeys[b.id]!,
        ),
        NoteSortOrder.titleDesc => compareNaturalTitles(
          titleKeys[b.id]!,
          titleKeys[a.id]!,
        ),
        NoteSortOrder.custom =>
          folderPos == null
              ? a.orderIndex.compareTo(b.orderIndex)
              : _compareByFolderPosition(a, b, folderPos),
      };
      if (primary != 0) return primary;

      // Spareggio DETERMINISTICO. `List.sort` di Dart non è stabile: con
      // `order_index` duplicati (note create prima di questa correzione, o
      // arrivate da altri dispositivi) l'ordine visualizzato cambiava da un
      // avvio all'altro, dando l'impressione che il riordino "tornasse
      // indietro".
      switch (order) {
        case NoteSortOrder.custom:
          final byUpdatedCustom = b.updatedAt.compareTo(a.updatedAt);
          if (byUpdatedCustom != 0) return byUpdatedCustom;
        case NoteSortOrder.createdDesc:
        case NoteSortOrder.createdAsc:
          // Note con la stessa data di creazione (import in blocco, note
          // arrivate da un altro dispositivo con data di ripiego): si usa
          // l'altra data come spareggio, nello stesso verso, prima dell'id.
          final byUpdatedCreated = order == NoteSortOrder.createdDesc
              ? b.updatedAt.compareTo(a.updatedAt)
              : a.updatedAt.compareTo(b.updatedAt);
          if (byUpdatedCreated != 0) return byUpdatedCreated;
        case NoteSortOrder.updatedDesc:
        case NoteSortOrder.updatedAsc:
        case NoteSortOrder.titleAsc:
        case NoteSortOrder.titleDesc:
          break;
      }
      return a.id.compareTo(b.id);
    });
    return sorted;
  }

  void selectNote(String? id) {
    if (state.activeNoteId != id) {
      // Fire-and-forget qui è accettabile: si sta solo cambiando la nota
      // attiva in UI, non si sta per interrogare "cosa è dirty" subito dopo
      // (a differenza di SyncNotifier.triggerSync, che invece DEVE attendere).
      flushPendingSavesInBackground();
      final sorted = _sort(state.notes, state.sortOrder);
      state = state.copyWith(notes: sorted, activeNoteId: () => id);
    }
  }

  void setSearchQuery(String query) {
    state = state.copyWith(searchQuery: query);
  }

  /// Imposta l'ordinamento della vista CORRENTE ("Tutte le note" o la cartella
  /// selezionata): le altre viste mantengono il proprio.
  Future<void> setSortOrder(NoteSortOrder order) async {
    flushPendingSavesInBackground();
    var notes = state.notes;

    if (order == NoteSortOrder.custom &&
        state.sortOrder != NoteSortOrder.custom) {
      // Passando all'ordine manuale si parte dall'ordine che l'utente sta
      // VEDENDO ora, e lo si rende esplicito e senza duplicati.
      final current = _sort(state.notes, state.sortOrder);
      if (_scope == _allScope) {
        // "Tutte le note": `order_index` sincronizzato (persistendo solo le
        // note che cambiano).
        final now = DateTime.now();
        final changed = <NoteModel>[];
        notes = <NoteModel>[];
        for (var i = 0; i < current.length; i++) {
          final n = current[i];
          if (n.orderIndex != i) {
            final u = n.copyWith(orderIndex: i, updatedAt: now);
            changed.add(u);
            notes.add(u);
          } else {
            notes.add(n);
          }
        }
        if (changed.isNotEmpty) {
          unawaited(
            _persist(
              () => _dao.updateMetadataOnlyBatch(
                changed.map((n) => n.toRow()).toList(),
              ),
              onError: (e, st) => _onBatchWriteFailed(changed, e, st),
            ),
          );
        }
      } else if ((_folderCustomOrders[_scope] ?? const <String>[]).isEmpty) {
        // Cartella senza ordine manuale salvato: lo si inizializza dall'ordine
        // visibile. Se esiste già, viene RICORDATO e riusato (l'ordine manuale
        // di una cartella sopravvive al passaggio ad altri criteri).
        _folderCustomOrders[_scope] = current.map((n) => n.id).toList();
        unawaited(_persistFolderOrders());
      }
    }

    _sortModes[_scope] = order;
    state = state.copyWith(notes: _sort(notes, order), sortOrder: order);
    await _persistSortModes();
  }

  /// Riordina manualmente le note (trascina e rilascia).
  ///
  /// [oldIndex]/[newIndex] sono indici nella lista MOSTRATA all'utente, che
  /// con una cartella selezionata è solo un sottoinsieme di `state.notes`
  /// (vedi `filteredNotesProvider`). [visibleIds] è quindi l'elenco degli id
  /// mostrati, nello stesso ordine: le note visibili vengono ridisposte
  /// negli STESSI slot che già occupavano nella lista globale, mentre le
  /// note non visibili restano dove sono.
  ///
  /// BUG CORRETTO: prima gli indici della lista filtrata venivano applicati
  /// direttamente alla lista globale, quindi con una cartella selezionata si
  /// spostava una nota SBAGLIATA e quella trascinata "tornava indietro".
  ///
  /// Solo le note il cui `order_index` cambia davvero vengono riscritte (e
  /// hanno `updated_at` aggiornato): un riordino non genera più un push di
  /// tutte le note dell'archivio.
  void reorderNotes(int oldIndex, int newIndex, {List<String>? visibleIds}) {
    flushPendingSavesInBackground();
    if (oldIndex < newIndex) {
      newIndex -= 1;
    }

    final global = _sort(state.notes, NoteSortOrder.custom);
    final visible = visibleIds ?? global.map((n) => n.id).toList();
    if (oldIndex < 0 || oldIndex >= visible.length) return;
    newIndex = newIndex.clamp(0, visible.length - 1);
    if (oldIndex == newIndex) return;

    final reorderedVisible = List<String>.from(visible);
    reorderedVisible.insert(newIndex, reorderedVisible.removeAt(oldIndex));

    final visibleSet = visible.toSet();
    final byId = <String, NoteModel>{for (final n in global) n.id: n};
    final slots = <int>[
      for (var i = 0; i < global.length; i++)
        if (visibleSet.contains(global[i].id)) i,
    ];
    // Lista mostrata ormai obsoleta (nota cancellata/sincronizzata nel
    // frattempo): meglio ignorare il gesto che spostare la nota sbagliata.
    if (slots.length != reorderedVisible.length) return;
    if (reorderedVisible.any((id) => !byId.containsKey(id))) return;

    final arranged = List<NoteModel>.from(global);
    for (var k = 0; k < slots.length; k++) {
      arranged[slots[k]] = byId[reorderedVisible[k]]!;
    }

    final wasCustom = state.sortOrder == NoteSortOrder.custom;

    if (_scope != _allScope) {
      // Vista di una CARTELLA: l'ordine manuale è un elenco di id locale a
      // questa cartella. Nessuna scrittura su SQLite, nessun `updated_at`
      // modificato e nessun effetto sulle altre viste.
      _folderCustomOrders[_scope] = arranged.map((n) => n.id).toList();
      _sortModes[_scope] = NoteSortOrder.custom;
      state = state.copyWith(notes: arranged, sortOrder: NoteSortOrder.custom);
      unawaited(_persistFolderOrders());
      if (!wasCustom) unawaited(_persistSortModes());
      return;
    }

    final now = DateTime.now();
    final changed = <NoteModel>[];
    final result = <NoteModel>[];
    for (var i = 0; i < arranged.length; i++) {
      final n = arranged[i];
      if (n.orderIndex != i) {
        final u = n.copyWith(orderIndex: i, updatedAt: now);
        changed.add(u);
        result.add(u);
      } else {
        result.add(n);
      }
    }

    // DATA-14: un pending in debounce tiene una copia con il vecchio
    // order_index; aggiornala alla versione riordinata così il timer non
    // annulla il riordino quando scatterà. (Il flush in background a inizio
    // metodo può averlo già preso in carico: in quel caso la scrittura
    // guardata di _persistPendingNote fonde comunque i metadati DB.)
    for (final note in changed) {
      if (_pendingNotes.containsKey(note.id)) {
        _pendingNotes[note.id] = note;
      }
    }

    state = state.copyWith(notes: result, sortOrder: NoteSortOrder.custom);
    if (!wasCustom) {
      // Il riordino attiva l'ordine manuale: va ricordato anche dopo il
      // riavvio, altrimenti `order_index` è persistito ma non usato.
      _sortModes[_scope] = NoteSortOrder.custom;
      unawaited(_persistSortModes());
    }
    if (changed.isNotEmpty) {
      unawaited(
        _persist(
          () => _dao.updateMetadataOnlyBatch(
            changed.map((n) => n.toRow()).toList(),
          ),
          onError: (e, st) => _onBatchWriteFailed(changed, e, st),
        ),
      );
    }
  }

  /// Inserisce in blocco note nuove (import da backup ZIP o file Markdown).
  ///
  /// Metodo dedicato perché [updateNote] passa dal debounce pensato per una
  /// sola nota attiva: in un loop solo l'ultima verrebbe scritta, perdendo
  /// le altre. Qui ogni nota viene scritta subito (`_dao.upsert`) con un solo
  /// aggiornamento Riverpod per il batch, senza toccare [activeNoteId].
  ///
  /// Non sovrascrive note esistenti: ogni voce riceve un nuovo id
  /// (`_uuid.v4()`). Conserva i metadati del manifest (date, preferito, pin,
  /// ordine manuale); senza manifest valgono i default dell'import legacy.
  Future<int> importNotesBulkDetailed(List<ImportedNote> items) async {
    if (items.isEmpty) return 0;

    final now = DateTime.now();
    // Dopo il massimo esistente (non `length`): gli indici possono avere
    // buchi o valori negativi (vedi createNote).
    final baseIndex = state.notes.isEmpty
        ? 0
        : state.notes.map((n) => n.orderIndex).reduce((a, b) => a > b ? a : b) +
              1;
    final newNotes = <NoteModel>[];
    for (var i = 0; i < items.length; i++) {
      // Senza manifest, istanti DISTINTI (1 ms l'uno dall'altro, l'ultimo =
      // now): con un unico `now` tutte le note importate avevano la stessa
      // data di creazione/modifica e il loro ordine reciproco era deciso
      // dall'UUID casuale, diverso a ogni avvio.
      final fallback = now.subtract(
        Duration(milliseconds: items.length - 1 - i),
      );
      // Il manifest è in UTC; il modello di dominio usa sempre DateTime
      // locali (come NoteModel.fromRow). Se manca createdAt si usa updatedAt
      // e, in ogni caso, la creazione non può superare l'ultima modifica.
      final updatedAt = (items[i].updatedAt ?? items[i].createdAt ?? fallback)
          .toLocal();
      var createdAt = (items[i].createdAt ?? updatedAt).toLocal();
      if (createdAt.isAfter(updatedAt)) createdAt = updatedAt;

      newNotes.add(
        NoteModel(
          id: _uuid.v4(),
          title: items[i].title,
          content: items[i].content,
          folderId: items[i].folderId,
          createdAt: createdAt,
          updatedAt: updatedAt,
          isFavorite: items[i].isFavorite,
          isPinned: items[i].isPinned,
          orderIndex: items[i].orderIndex ?? baseIndex + i,
        ),
      );
    }

    state = state.copyWith(
      notes: _sort([...state.notes, ...newNotes], state.sortOrder),
    );

    try {
      await _persistStrict(
        () => _dao.upsertBatch(newNotes.map((n) => n.toRow()).toList()),
      );
    } catch (e, st) {
      // STAB-06: rollback chirurgico — rimuovi solo le note importate ancora
      // identiche a come sono state inserite. Una nota importata e già
      // modificata dall'utente, o qualunque altra modifica intervenuta
      // durante il batch, non deve sparire con lo snapshot precedente: la
      // versione modificata resta e va in retry di scrittura.
      if (mounted) {
        final importedById = {for (final n in newNotes) n.id: n};
        final kept = <NoteModel>[];
        for (final note in state.notes) {
          final imported = importedById[note.id];
          if (imported == null) {
            kept.add(note);
          } else if (!identical(note, imported)) {
            kept.add(note);
            if (!_pendingNotes.containsKey(note.id)) {
              _failedNotes[note.id] = note;
            }
          }
        }
        state = state.copyWith(notes: kept);
        if (_failedNotes.isNotEmpty) {
          _markWriteError(e);
          _scheduleWriteRetry();
        }
        debugPrint('NotesNotifier: import bulk fallito: $e\n$st');
      }
      rethrow;
    }

    return newNotes.length;
  }

  /// Indice per una nuova nota in cima all'ordine manuale: un valore
  /// INFERIORE al minimo esistente, invece di incrementare in memoria l'indice
  /// di tutte le altre. Quell'incremento non veniva mai scritto su SQLite,
  /// quindi in DB restavano molte note con lo stesso `order_index` e, al
  /// riavvio, l'ordine manuale risultava scombinato.
  int _nextTopOrderIndex() {
    if (state.notes.isEmpty) return 0;
    return state.notes
            .map((n) => n.orderIndex)
            .reduce((a, b) => a < b ? a : b) -
        1;
  }

  NoteModel createNote({String? folderId}) {
    _notifyNoteActivity();
    flushPendingSavesInBackground();
    final now = DateTime.now();
    final newOrderIndex = _nextTopOrderIndex();
    final newNote = NoteModel(
      id: _uuid.v4(),
      title: '',
      content: '',
      folderId: folderId,
      createdAt: now,
      updatedAt: now,
      orderIndex: newOrderIndex,
    );

    state = state.copyWith(
      notes: _sort([newNote, ...state.notes], state.sortOrder),
      activeNoteId: () => newNote.id,
    );
    _saveNote(newNote);
    return newNote;
  }

  /// Crea una nota con titolo e contenuto già pronti (apertura di un file
  /// esterno o di una cartella) e la persiste SUBITO, senza passare dal
  /// debounce dell'editor: se l'app viene chiusa nel mezzo secondo successivo,
  /// il contenuto letto dal file non deve andare perso.
  ///
  /// Come [createNote], la nuova nota diventa quella attiva. A differenza
  /// dell'importazione in blocco (che resta in background), qui l'utente ha
  /// appena chiesto di aprire QUEL file: la nota deve comparire nell'editor.
  Future<NoteModel> createNoteFromContent({
    required String title,
    required String content,
    String? folderId,
  }) async {
    _notifyNoteActivity();
    flushPendingSavesInBackground();
    final now = DateTime.now();
    final newOrderIndex = _nextTopOrderIndex();
    final newNote = NoteModel(
      id: _uuid.v4(),
      title: title,
      content: content,
      folderId: folderId,
      createdAt: now,
      updatedAt: now,
      orderIndex: newOrderIndex,
    );

    final previousActiveId = state.activeNoteId;
    state = state.copyWith(
      notes: _sort([newNote, ...state.notes], state.sortOrder),
      activeNoteId: () => newNote.id,
    );

    try {
      await _persistStrict(() => _dao.upsert(newNote.toRow()));
    } catch (e, st) {
      // STAB-06: rimuovi solo questa nota, e solo se non è stata modificata
      // nel frattempo; ripristina la selezione solo se è ancora la nostra.
      if (mounted) {
        final current = state.notes
            .where((n) => n.id == newNote.id)
            .firstOrNull;
        if (current != null && identical(current, newNote)) {
          final notes = state.notes.where((n) => n.id != newNote.id).toList();
          state = state.copyWith(
            notes: notes,
            activeNoteId: () => state.activeNoteId == newNote.id
                ? previousActiveId
                : state.activeNoteId,
          );
        } else if (current != null && !_pendingNotes.containsKey(newNote.id)) {
          _failedNotes[newNote.id] = current;
          _markWriteError(e);
          _scheduleWriteRetry();
          debugPrint('NotesNotifier: createNoteFromContent fallita: $e\n$st');
        }
      }
      rethrow;
    }
    return newNote;
  }

  void updateNote(String id, {String? title, String? content}) {
    final index = state.notes.indexWhere((n) => n.id == id);
    if (index == -1) return;

    final existing = state.notes[index];
    // BUG CORRETTO: ogni chiamata aggiornava `updatedAt` e marcava la nota
    // "dirty" anche se testo e titolo erano identici (es. callback
    // dell'editor/toolbar senza modifica reale): la nota saliva in cima
    // all'ordinamento per "ultima modifica" e veniva rispedita al server
    // senza motivo.
    final newTitle = title ?? existing.title;
    final newContent = content ?? existing.content;
    if (newTitle == existing.title && newContent == existing.content) return;
    // Battitura reale nell'editor: attività per la manutenzione in
    // background, senza svegliare la sync (vedi [onNoteActivity]).
    _notifyNoteActivity();

    final updatedNote = existing.copyWith(
      title: newTitle,
      content: newContent,
      updatedAt: DateTime.now(),
    );

    final updatedList = List<NoteModel>.from(state.notes);
    updatedList[index] = updatedNote;

    state = state.copyWith(notes: updatedList);
    _debouncedPersist(updatedNote, base: existing);
  }

  /// Sposta una nota in un'altra cartella (o fuori da ogni cartella, se
  /// `targetFolderId` è null). Semplice aggiornamento di `folder_id`: nessun
  /// "vecchio percorso / nuovo percorso" da tenere in giro per la sync, a
  /// differenza della generazione precedente basata su file.
  Future<void> moveNote(String id, String? targetFolderId) async {
    // Attività segnalata subito, prima del flush: la manutenzione in
    // background deve restare in pausa anche durante l'attesa.
    final before = state.notes.where((n) => n.id == id).firstOrNull;
    if (before != null && before.folderId != targetFolderId) {
      _notifyNoteActivity();
    }
    // Scrive PRIMA l'eventuale testo ancora in debounce: altrimenti il timer
    // (che tiene una copia VECCHIA della nota, con il vecchio `folder_id`)
    // scatterebbe dopo lo spostamento e, con `ConflictAlgorithm.replace`,
    // riporterebbe la nota nella cartella di origine.
    await flushPendingSaves();
    final index = state.notes.indexWhere((n) => n.id == id);
    if (index == -1) return;

    final existing = state.notes[index];
    if (existing.folderId == targetFolderId) return;

    final updatedNote = existing.copyWith(
      folderId: () => targetFolderId,
      updatedAt: DateTime.now(),
    );

    final updatedList = List<NoteModel>.from(state.notes);
    updatedList[index] = updatedNote;

    state = state.copyWith(notes: _sort(updatedList, state.sortOrder));
    try {
      await _persistStrict(() => _dao.updateMetadataOnly(updatedNote.toRow()));
      _failedNotes.remove(id);
      _failedBases.remove(id);
    } catch (e, st) {
      // STAB-06: ripristina solo questa nota, e solo se nel frattempo non è
      // stata modificata/cancellata; altrimenti la versione corrente resta
      // e va in retry (contiene già anche lo spostamento).
      if (mounted) {
        final current = state.notes.where((n) => n.id == id).firstOrNull;
        if (current != null && identical(current, updatedNote)) {
          _replaceInState(existing);
        } else if (current != null && !_pendingNotes.containsKey(id)) {
          _failedNotes[id] = current;
          _markWriteError(e);
          _scheduleWriteRetry();
          debugPrint('NotesNotifier: moveNote fallita: $e\n$st');
        }
      }
      rethrow;
    }
  }

  Future<void> deleteNote(String id) async {
    // Stessa causa di moveNote: una scrittura in debounce non ancora
    // eseguita sovrascriverebbe il tombstone e la nota "risorgerebbe".
    await flushPendingSaves();
    final index = state.notes.indexWhere((n) => n.id == id);
    if (index == -1) return;

    final nowMillis = DateTime.now().toUtc().millisecondsSinceEpoch;
    final tombstoneRow = state.notes[index]
        .toRow(deletedAt: nowMillis)
        .copyWith(updatedAt: nowMillis);

    final updatedList = state.notes.where((n) => n.id != id).toList();
    String? nextActiveId;
    if (state.activeNoteId == id) {
      nextActiveId = updatedList.isNotEmpty ? updatedList.first.id : null;
    } else {
      nextActiveId = state.activeNoteId;
    }

    final deletedNote = state.notes[index];
    final previousActiveId = state.activeNoteId;
    state = state.copyWith(
      notes: updatedList,
      activeNoteId: () => nextActiveId,
    );
    try {
      await _persistStrict(() => _dao.updateMetadataOnly(tombstoneRow));
      _failedNotes.remove(id);
      _failedBases.remove(id);
      _notifyMutationCommitted();
    } catch (_) {
      // STAB-06: reinserisci solo la nota cancellata (se non è già ricomparsa
      // da un refresh) e ripristina la selezione solo se è ancora quella
      // impostata dalla cancellazione: modifiche/selezioni intervenute
      // durante la scrittura fallita non vanno annullate.
      if (mounted && !state.notes.any((n) => n.id == id)) {
        state = state.copyWith(
          notes: _sort([...state.notes, deletedNote], state.sortOrder),
          activeNoteId: () => state.activeNoteId == nextActiveId
              ? previousActiveId
              : state.activeNoteId,
        );
      }
      rethrow;
    }
  }

  /// Crea una copia della nota [id] (stessa cartella, stesso contenuto) e la
  /// rende attiva. Il titolo riceve [copySuffix] se non è vuoto. Restituisce
  /// la nuova nota, o `null` se [id] non esiste.
  NoteModel? duplicateNote(String id, {String copySuffix = ' (copy)'}) {
    final index = state.notes.indexWhere((n) => n.id == id);
    if (index == -1) return null;
    final source = state.notes[index];

    final copy = createNote(folderId: source.folderId);
    final newTitle = source.title.trim().isEmpty
        ? source.title
        : '${source.title}$copySuffix';
    updateNote(copy.id, title: newTitle, content: source.content);
    _notifyMutationCommitted();
    return state.notes.firstWhere((n) => n.id == copy.id, orElse: () => copy);
  }

  Future<void> togglePin(String id) => _toggleNoteFlag(
    id,
    (note) =>
        note.copyWith(isPinned: !note.isPinned, updatedAt: DateTime.now()),
  );

  Future<void> toggleFavorite(String id) => _toggleNoteFlag(
    id,
    (note) =>
        note.copyWith(isFavorite: !note.isFavorite, updatedAt: DateTime.now()),
  );

  /// Sostituisce la nota in [index] mantenendo l'ordinamento corrente.
  void _replaceNoteAt(int index, NoteModel note) {
    final updatedList = List<NoteModel>.from(state.notes);
    updatedList[index] = note;
    state = state.copyWith(notes: _sort(updatedList, state.sortOrder));
  }

  /// Applica un flag a una nota esistente, riordina e persiste. La scrittura
  /// passa dalla coda come le altre modifiche (vedi [moveNote]).
  Future<void> _toggleNoteFlag(
    String id,
    NoteModel Function(NoteModel note) update,
  ) async {
    await flushPendingSaves();
    final index = state.notes.indexWhere((n) => n.id == id);
    if (index == -1) return;

    final updatedNote = update(state.notes[index]);
    _replaceNoteAt(index, updatedNote);
    await _persist(
      () => _dao.updateMetadataOnly(updatedNote.toRow()),
      onSuccess: () {
        _onNoteWriteSucceeded(updatedNote.id);
        _notifyMutationCommitted();
      },
      onError: (e, st) => _onNoteWriteFailed(updatedNote, e, st),
    );
  }

  /// Aggiorna i metadati modificabili dal dialog della nota. Anche
  /// `createdAt` è sincronizzato: una modifica bumpa `updatedAt` e passa dal
  /// normale upsert dirty, così il server applica la stessa risoluzione LWW
  /// degli altri campi.
  Future<void> updateMetadata(
    String id, {
    bool? isFavorite,
    bool? isPinned,
    DateTime? createdAt,
    int? orderIndex,
  }) async {
    await flushPendingSaves();
    final index = state.notes.indexWhere((n) => n.id == id);
    if (index == -1) return;

    final existing = state.notes[index];
    final nextFavorite = isFavorite ?? existing.isFavorite;
    final nextPinned = isPinned ?? existing.isPinned;
    final nextOrder = orderIndex ?? existing.orderIndex;
    final nextCreatedAt = (createdAt ?? existing.createdAt).toLocal();

    final syncChanged =
        nextFavorite != existing.isFavorite ||
        nextPinned != existing.isPinned ||
        nextOrder != existing.orderIndex ||
        nextCreatedAt != existing.createdAt;
    if (!syncChanged) return;

    final now = DateTime.now();
    final normalizedCreatedAt = nextCreatedAt.isAfter(now)
        ? now
        : nextCreatedAt;
    final updatedNote = existing.copyWith(
      isFavorite: nextFavorite,
      isPinned: nextPinned,
      orderIndex: nextOrder,
      createdAt: normalizedCreatedAt,
      updatedAt: now,
    );

    _replaceNoteAt(index, updatedNote);

    await _persist(
      () => _dao.updateMetadataOnly(updatedNote.toRow()),
      onSuccess: () {
        _onNoteWriteSucceeded(updatedNote.id);
        _notifyMutationCommitted();
      },
      onError: (e, st) => _onNoteWriteFailed(updatedNote, e, st),
    );
  }
}

final notesProvider = StateNotifierProvider<NotesNotifier, NotesState>((ref) {
  final notifier = NotesNotifier(
    // Nota aperta nell'ultima sessione (null se nessuna).
    initialActiveNoteId: ref.read(sessionSnapshotProvider).noteId,
    onMutationCommitted: ref.read(noteMutationEventsProvider).notifyChanged,
    onNoteActivity: ref.read(noteActivityEventsProvider).notifyActivity,
  );
  // La cartella selezionata vive in un provider dedicato: notesProvider non
  // dipende da folderProvider (che a sua volta legge notesProvider nella
  // cascade), evitando un ciclo di dipendenze.
  ref.listen<String?>(
    selectedFolderScopeProvider,
    (previous, next) => notifier.setScope(next),
    fireImmediately: true,
  );
  return notifier;
});

/// Provider for the currently active note.
///
/// STAB-16: se `activeNoteId` non è (ancora/più) in lista restituisce `null`,
/// MAI la prima nota: shortcut/toolbar/export non devono agire in silenzio
/// su una nota diversa da quella attiva durante le transizioni sync/refresh.
final activeNoteProvider = Provider<NoteModel?>((ref) {
  final activeNoteId = ref.watch(notesProvider.select((s) => s.activeNoteId));
  if (activeNoteId == null) return null;
  final notes = ref.watch(notesProvider.select((s) => s.notes));
  for (final note in notes) {
    if (note.id == activeNoteId) return note;
  }
  return null;
});
