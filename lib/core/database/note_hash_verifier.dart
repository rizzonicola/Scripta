import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'note_content_hash.dart';
import 'notes_dao.dart';
import 'sync_meta_dao.dart';

/// Verificatore periodico dell'impronta del contenuto delle note
/// (opzione A: controllo a blocchi in background, sola manutenzione).
///
/// A ogni chiamata [runBlock] verifica AL MASSIMO un blocco limitato per
/// conteggio ([maxNotesPerBlock], default 200 note), per byte di
/// contenuto ([maxBytesPerBlock], default 512 KiB: il chunk carica
/// solo i contenuti selezionati, mai la coda intera a ogni tick) e per
/// tempo di hashing ([maxHashTime], default ~8 ms): il costo di un
/// blocco è quindi costante anche con 100.000 note, e una passata
/// completa è solo la somma di blocchi riprendibili. Il budget byte
/// è stretto: la prima nota del blocco viene sempre processata
/// (anche enorme, oltre budget da sola, così non blocca
/// l'avanzamento), le successive solo se il cumulativo più la loro
/// dimensione resta entro [maxBytesPerBlock].
///
/// Sola manutenzione dell'impronta: l'unica scrittura sulle note è
/// [NotesDao.repairFingerprintIfContentUnchanged], che tocca esclusivamente
/// le due colonne dell'impronta e solo se il contenuto è ancora quello
/// letto. Mai `dirty`, `updated_at` o `content`: nessuna nota viene
/// alterata e non si genera traffico di sync. L'interruzione in qualsiasi
/// punto è innocua e idempotente: il checkpoint si persiste solo a blocco
/// finito, quindi un blocco interrotto viene semplicemente riverificato
/// (le riparazioni già fatte risultano corrette e non si ripetono).
///
/// Formato dei valori in `sync_meta` (chiavi del contratto
/// `note_content_hash.dart`, accesso generico di [SyncMetaDao]):
/// - `notehash:v1:checkpoint`: JSON compatto
///   `{"v":1,"after":"<id>","checked":<n>,"repairs":<n>}` dove `after` è
///   l'id dell'ultima nota verificata nella passata in corso (cursore
///   keyset per [NotesDao.noteHashCheckChunk]) e `checked`/`repairs` sono
///   i totali cumulativi della passata. Chiave assente = nessuna passata
///   in corso.
/// - `notehash:v1:completed_at`: intero decimale in stringa, millisecondi
///   Unix (UTC) di completamento dell'ultima passata completa. Chiave
///   assente = nessuna passata mai completata.
///
/// Qualsiasi valore fuori formato è corrotto e non blocca mai il
/// verificatore: checkpoint corrotto = si scarta e la passata ricomincia
/// da capo, ma sempre subordinata alla cadenza di `completed_at` (con un
/// completamento recente la ripartenza attende la scadenza: stato
/// contraddittorio, la manutenzione può aspettare); `completed_at`
/// corrotto (o nel futuro) = come se nessuna passata fosse mai stata
/// completata.
///
/// Cadenza delle passate: completata una passata, la successiva parte dopo
/// [fullPassInterval] (~7 giorni). Parte invece subito, senza attendere
/// l'intervallo, quando le impronte possono mancare: nessuna passata mai
/// completata (es. primo avvio dopo la migrazione che ha aggiunto le
/// colonne, dove le note esistenti hanno impronta NULL) oppure una
/// passata già in corso da riprendere (checkpoint presente). Dentro una
/// passata, i blocchi che riparano impronte mancanti/stantie segnalano
/// [NoteHashBlockResult.needsBackfill]: chi schedula i tick li rende più
/// frequenti (backfill adattivo) senza alzare il tetto del blocco.
class NoteHashVerifier {
  NoteHashVerifier({
    NotesDao? notesDao,
    SyncMetaDao? syncMetaDao,
    DateTime Function()? now,
    int Function()? monotonicMicros,
    this.maxNotesPerBlock = defaultMaxNotesPerBlock,
    this.maxBytesPerBlock = defaultMaxBytesPerBlock,
    this.maxHashTime = defaultMaxHashTime,
    this.fullPassInterval = defaultFullPassInterval,
  }) : _notesDao = notesDao ?? NotesDao(),
       _syncMetaDao = syncMetaDao ?? SyncMetaDao(),
       _now = now ?? DateTime.now,
       _monotonicMicros = monotonicMicros ?? _defaultMonotonicMicros {
    if (maxNotesPerBlock <= 0) {
      throw ArgumentError.value(
        maxNotesPerBlock,
        'maxNotesPerBlock',
        'deve essere positivo',
      );
    }
    if (maxBytesPerBlock <= 0) {
      throw ArgumentError.value(
        maxBytesPerBlock,
        'maxBytesPerBlock',
        'deve essere positivo',
      );
    }
    if (maxHashTime <= Duration.zero) {
      throw ArgumentError.value(
        maxHashTime,
        'maxHashTime',
        'deve essere positivo',
      );
    }
  }

  static const int defaultMaxNotesPerBlock = 200;
  static const int defaultMaxBytesPerBlock = 512 * 1024;
  static const Duration defaultMaxHashTime = Duration(milliseconds: 8);
  static const Duration defaultFullPassInterval = Duration(days: 7);

  static final Stopwatch _stopwatch = Stopwatch()..start();
  static int _defaultMonotonicMicros() => _stopwatch.elapsedMicroseconds;

  final NotesDao _notesDao;
  final SyncMetaDao _syncMetaDao;
  final DateTime Function() _now;
  final int Function() _monotonicMicros;

  /// Tetto di note verificate per blocco.
  final int maxNotesPerBlock;

  /// Tetto di byte di contenuto caricati/verificati per blocco.
  final int maxBytesPerBlock;

  /// Tetto di tempo di hashing per blocco (controllato tra una nota e
  /// l'altra; la singola nota in corso finisce sempre).
  final Duration maxHashTime;

  /// Intervallo minimo tra due passate complete.
  final Duration fullPassInterval;

  /// Verifica un blocco, salvo pausa o passata non dovuta.
  ///
  /// [shouldPause] viene consultato prima del blocco e tra una nota e
  /// l'altra: se diventa vero (sync partita, attività recente, app non
  /// più in primo piano) il blocco si ferma alla nota corrente, persiste
  /// il checkpoint di quanto già verificato e restituisce
  /// [NoteHashBlockStatus.paused]. La ripresa è dal checkpoint, senza
  /// riverificare le note già fatte.
  Future<NoteHashBlockResult> runBlock({bool Function()? shouldPause}) async {
    if (shouldPause?.call() ?? false) {
      return const NoteHashBlockResult._(status: NoteHashBlockStatus.paused);
    }

    final checkpoint = await _readCheckpoint();
    if (checkpoint == null) {
      // Nessuna passata in corso: si parte solo se dovuta (mai completata
      // o intervallo lungo trascorso). Con checkpoint presente invece si
      // riprende subito, qualunque sia completed_at.
      final completedAt = await _readCompletedAt();
      if (completedAt != null) {
        final dueAt = completedAt.add(fullPassInterval);
        if (_now().isBefore(dueAt)) {
          return NoteHashBlockResult._(
            status: NoteHashBlockStatus.notDue,
            nextPassDueAt: dueAt,
          );
        }
      }
    }

    final chunkResult = await _notesDao.noteHashCheckChunk(
      afterId: checkpoint?.afterId,
      limit: maxNotesPerBlock,
      maxBytes: maxBytesPerBlock,
    );
    final chunk = chunkResult.rows;

    // Ricontrollo dopo gli await iniziali: se sync/attività sono partite
    // mentre si leggevano checkpoint e chunk, non si processa nemmeno la
    // prima nota. Checkpoint intatto: si riprende da lì al prossimo tick.
    if (shouldPause?.call() ?? false) {
      return const NoteHashBlockResult._(status: NoteHashBlockStatus.paused);
    }

    var checked = 0;
    var repaired = 0;
    var checkedBytes = 0;
    String? lastCheckedId;
    final startedMicros = _monotonicMicros();
    for (final row in chunk) {
      if (checked > 0) {
        // Tetto di tempo e pausa si controllano tra una nota e
        // l'altra: la prima nota del blocco si processa sempre
        // (progresso garantito anche se il suo hash da solo supera
        // il budget).
        if (_monotonicMicros() - startedMicros >= maxHashTime.inMicroseconds) {
          break;
        }
        if (shouldPause?.call() ?? false) {
          break;
        }
      }
      final fingerprint = computeNoteContentFingerprint(row.content);
      // Budget byte stretto: dopo la prima, una nota entra solo se
      // cumulativo + dimensione resta entro budget (una enorme dopo
      // una piccola va al blocco dopo, da sola). Il chunk DAO già
      // seleziona così; qui è la guardia se arrivasse più largo
      // (l'hash della riga esclusa è l'unico costo sprecato).
      if (checked > 0 && checkedBytes + fingerprint.bytes > maxBytesPerBlock) {
        break;
      }
      checkedBytes += fingerprint.bytes;
      if (row.storedFingerprint != fingerprint) {
        // Impronta mancante, malformata o stantia: riparazione protetta,
        // mai dirty/updated_at/content. Se il contenuto è cambiato tra
        // lettura e scrittura la riparazione non avviene: la nota ha già
        // l'impronta nuova dal percorso di scrittura del DAO, o verrà
        // ricontrollata alla prossima passata. Il checkpoint avanza
        // comunque, altrimenti una nota in continua modifica stallerebbe
        // la passata per sempre.
        // Impronta già calcolata qui: la riparazione non ri-hasha.
        final done = await _notesDao.repairFingerprintIfContentUnchanged(
          row.id,
          row.content,
          fingerprint: fingerprint,
        );
        if (done) repaired++;
      }
      checked++;
      lastCheckedId = row.id;
    }

    final passChecked = (checkpoint?.checked ?? 0) + checked;
    final passRepairs = (checkpoint?.repairs ?? 0) + repaired;
    // Chunk processato per intero e nessuna riga oltre = fine
    // tabella: passata completa senza blocco vuoto aggiuntivo. Un
    // chunk tagliato dal budget byte ha hasMore vero anche se corto,
    // e un chunk vuoto con hasMore vero (righe sparite tra le due
    // query del DAO) NON è fine tabella: hasMore decide sempre.
    final passComplete = checked == chunk.length && !chunkResult.hasMore;

    if (passComplete) {
      await _syncMetaDao.deleteMetaValue(noteHashCheckpointKey);
      await _syncMetaDao.setMetaValue(
        noteHashCompletedAtKey,
        _now().toUtc().millisecondsSinceEpoch.toString(),
      );
      return NoteHashBlockResult._(
        status: NoteHashBlockStatus.completed,
        checked: checked,
        repaired: repaired,
        passChecked: passChecked,
        passRepairs: passRepairs,
      );
    }

    // Passata in corso: checkpoint riprendibile sul cursore
    // dell'ultima nota verificata. Chunk vuoto con hasMore e nessun
    // checkpoint precedente: nulla da persistere (nessun cursore da
    // inventare), il prossimo tick riprova dall'inizio; con
    // checkpoint, si riscrive invariato.
    if (lastCheckedId != null || checkpoint != null) {
      await _writeCheckpoint(
        _Checkpoint(
          afterId: lastCheckedId ?? checkpoint!.afterId,
          checked: passChecked,
          repairs: passRepairs,
        ),
      );
    }
    final pausedNow = shouldPause?.call() ?? false;
    return NoteHashBlockResult._(
      status: pausedNow
          ? NoteHashBlockStatus.paused
          : NoteHashBlockStatus.progressed,
      checked: checked,
      repaired: repaired,
      passChecked: passChecked,
      passRepairs: passRepairs,
    );
  }

  Future<_Checkpoint?> _readCheckpoint() async {
    final raw = await _syncMetaDao.getMetaValue(noteHashCheckpointKey);
    if (raw == null) return null;
    final parsed = _Checkpoint.tryParse(raw);
    if (parsed == null) {
      // Corrotto: si scarta e la passata ricomincia da capo, subordinata
      // però alla cadenza di completed_at (vedi testa del file). Nessun
      // danno: le impronte già riparate restano corrette.
      await _syncMetaDao.deleteMetaValue(noteHashCheckpointKey);
    }
    return parsed;
  }

  Future<void> _writeCheckpoint(_Checkpoint checkpoint) =>
      _syncMetaDao.setMetaValue(noteHashCheckpointKey, checkpoint.encode());

  /// Istante dell'ultima passata completa, o null se mai completata o
  /// valore corrotto/nel futuro (in dubbio si verifica, non si salta).
  Future<DateTime?> _readCompletedAt() async {
    final raw = await _syncMetaDao.getMetaValue(noteHashCompletedAtKey);
    if (raw == null) return null;
    final millis = int.tryParse(raw);
    // Confronto in millisecondi PRIMA di costruire il DateTime: un valore
    // enorme ma parsabile (es. int64 max) farebbe lanciare RangeError a
    // fromMillisecondsSinceEpoch, bloccando il verificatore a ogni tick.
    // Futuro/enorme = corrotto, come un valore non parsabile.
    if (millis == null ||
        millis <= 0 ||
        millis > _now().millisecondsSinceEpoch) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true);
  }
}

enum NoteHashBlockStatus {
  /// Pausa attiva (sync, attività recente, background): nulla verificato
  /// oltre quanto già persistito nel checkpoint.
  paused,

  /// Ultima passata completa troppo recente: prossima dovuta a
  /// [NoteHashBlockResult.nextPassDueAt].
  notDue,

  /// Blocco verificato, passata ancora in corso (checkpoint persistito).
  progressed,

  /// Passata completa: checkpoint rimosso, `completed_at` aggiornato.
  completed,
}

/// Esito di un blocco di [NoteHashVerifier.runBlock].
class NoteHashBlockResult {
  const NoteHashBlockResult._({
    required this.status,
    this.checked = 0,
    this.repaired = 0,
    this.passChecked = 0,
    this.passRepairs = 0,
    this.nextPassDueAt,
  });

  @visibleForTesting
  const NoteHashBlockResult.forTest({
    required this.status,
    this.checked = 0,
    this.repaired = 0,
    this.passChecked = 0,
    this.passRepairs = 0,
    this.nextPassDueAt,
  });

  final NoteHashBlockStatus status;

  /// Note verificate in questo blocco (<= tetto di conteggio).
  final int checked;

  /// Impronte mancanti/stantie riparate in questo blocco.
  final int repaired;

  /// Totali cumulativi della passata in corso (o appena completata).
  final int passChecked;
  final int passRepairs;

  /// Solo per [NoteHashBlockStatus.notDue]: quando la prossima passata
  /// diventa dovuta.
  final DateTime? nextPassDueAt;

  /// True se il blocco ha trovato impronte da riparare: chi schedula i
  /// tick accelera (backfill) mantenendo lo stesso tetto di blocco.
  bool get needsBackfill => repaired > 0;
}

/// Checkpoint persistito, formato documentato in testa al file.
class _Checkpoint {
  const _Checkpoint({
    required this.afterId,
    required this.checked,
    required this.repairs,
  });

  final String afterId;
  final int checked;
  final int repairs;

  String encode() => jsonEncode({
    'v': 1,
    'after': afterId,
    'checked': checked,
    'repairs': repairs,
  });

  static _Checkpoint? tryParse(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;
    final after = decoded['after'];
    final checked = decoded['checked'];
    final repairs = decoded['repairs'];
    if (decoded['v'] != 1 ||
        after is! String ||
        after.isEmpty ||
        checked is! int ||
        checked < 0 ||
        repairs is! int ||
        repairs < 0) {
      return null;
    }
    return _Checkpoint(afterId: after, checked: checked, repairs: repairs);
  }
}
