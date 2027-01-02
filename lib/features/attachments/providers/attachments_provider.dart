import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show debugPrint, listEquals, mapEquals, setEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
// StateNotifier è "legacy" in Riverpod 3 (stesso import di notes_provider.dart).
import 'package:flutter_riverpod/legacy.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../core/database/attachments_dao.dart';
import '../../../core/l10n/attachment_strings.dart';
import '../../sync/providers/sync_provider.dart';
import '../attachment_constants.dart';
import '../models/attachment_model.dart';
import '../presentation/attachment_snackbar.dart';
import '../services/attachment_exceptions.dart';
import '../services/attachment_ingestor.dart';
import '../services/attachment_store.dart';
import '../services/attachment_transfer_service.dart';
import '../services/pdf_position_store.dart';
import 'attachment_services_provider.dart';

/// Esito dell'aggiunta di un file come allegato.
enum AttachmentAddResult { added, unsupported, tooLarge, error }

/// Stato della lista degli allegati ATTIVI.
///
/// [availableShas] = hash dei file presenti nello store locale (la lista non
/// fa mai `File.existsSync` nel `build`); [transfers] = avanzamento/errori
/// dei trasferimenti in corso (copiato da `AttachmentTransferService`).
class AttachmentsState {
  final List<AttachmentModel> items;
  final bool loaded;
  final Set<String> availableShas;
  final Map<String, TransferProgress> transfers;

  const AttachmentsState({
    this.items = const [],
    this.loaded = false,
    this.availableShas = const {},
    this.transfers = const {},
  });

  AttachmentsState copyWith({
    List<AttachmentModel>? items,
    bool? loaded,
    Set<String>? availableShas,
    Map<String, TransferProgress>? transfers,
  }) {
    return AttachmentsState(
      items: items ?? this.items,
      loaded: loaded ?? this.loaded,
      availableShas: availableShas ?? this.availableShas,
      transfers: transfers ?? this.transfers,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AttachmentsState &&
      other.loaded == loaded &&
      listEquals(other.items, items) &&
      setEquals(other.availableShas, availableShas) &&
      mapEquals(other.transfers, transfers);

  @override
  int get hashCode =>
      Object.hash(loaded, Object.hashAll(items), availableShas.length);
}

/// Gestisce gli allegati come entità SEPARATA dalle note: legge/scrive la
/// tabella `attachments` tramite [AttachmentsDao], non usa `NotesNotifier`.
class AttachmentsNotifier extends StateNotifier<AttachmentsState>
    implements AttachmentIngestor {
  AttachmentsNotifier(this._ref) : super(const AttachmentsState()) {
    _dao = _ref.read(attachmentsDaoProvider);
    _store = _ref.read(attachmentStoreProvider);
    _bridge = _ref.read(attachmentSyncBridgeProvider);
    _transfer = _ref.read(attachmentTransferServiceProvider);
    _bridge.revision.addListener(_onBridgeChanged);
    _transfer.progress.addListener(_onProgressChanged);
    unawaited(load());
  }

  final Ref _ref;
  late final AttachmentsDao _dao;
  late final AttachmentStore _store;
  late final AttachmentSyncBridge _bridge;
  late final AttachmentTransferService _transfer;
  final _uuid = const Uuid();
  bool _warnedServerOld = false;
  Timer? _gcTimer;
  Future<void>? _refreshing;
  bool _refreshAgain = false;

  @override
  void dispose() {
    _gcTimer?.cancel();
    _bridge.revision.removeListener(_onBridgeChanged);
    _transfer.progress.removeListener(_onProgressChanged);
    super.dispose();
  }

  void _onBridgeChanged() {
    if (mounted) unawaited(refreshFromDb());
  }

  void _onProgressChanged() {
    if (!mounted) return;
    state = state.copyWith(transfers: _transfer.progress.value);
  }

  /// Primo caricamento (all'avvio, dopo che il DB è pronto). Al termine, una
  /// sola GC dello store: elimina i file non più referenziati.
  Future<void> load() async {
    await refreshFromDb();
    if (!mounted) return;
    // GC in differita (mai nel percorso critico di startup), annullabile.
    _gcTimer?.cancel();
    _gcTimer = Timer(const Duration(seconds: 30), () async {
      if (!mounted) return;
      try {
        await _store.gc(await _dao.shasInUse());
      } catch (e) {
        debugPrint('AttachmentsNotifier: GC non riuscita (${e.runtimeType})');
      }
    });
  }

  /// Rilegge righe attive e file disponibili. Chiamate ravvicinate si
  /// accorpano: se ne arriva una mentre ne gira un'altra, ne segue UNA sola.
  Future<void> refreshFromDb() {
    final running = _refreshing;
    if (running != null) {
      _refreshAgain = true;
      return running;
    }
    final future = () async {
      try {
        do {
          _refreshAgain = false;
          await _refreshOnce();
        } while (_refreshAgain && mounted);
      } catch (e) {
        debugPrint('AttachmentsNotifier.refreshFromDb: ${e.runtimeType}');
      } finally {
        _refreshing = null;
      }
    }();
    _refreshing = future;
    return future;
  }

  Future<void> _refreshOnce() async {
    final rows = await _dao.getAllActive();
    final available = await _store.listAvailableShas();
    if (!mounted) return;
    final items = <AttachmentModel>[];
    for (final row in rows) {
      final model = AttachmentModel.fromRow(row);
      if (model != null) items.add(model);
    }
    state = state.copyWith(
      items: items,
      loaded: true,
      availableShas: available,
      transfers: _transfer.progress.value,
    );
    // A ogni refresh, fuori dal percorso critico: ripulisce le
    // posizioni PDF di allegati cancellati da un altro dispositivo
    // anche senza riavvio. Costo trascurabile (chiavi già in
    // memoria) e gli id non attivi sono orfani per definizione.
    // Gli id attivi si rileggono dentro il prune (serializzato con
    // le scritture di posizione): lo snapshot [rows] di questo
    // refresh potrebbe precedere un allegato nuovo con posizione
    // già scritta, che un prune su snapshot cancellerebbe.
    unawaited(
      PdfPositionStore.pruneOrphans(
        () async => {for (final row in await _dao.getAllActive()) row.id},
      ),
    );
  }

  // ---- aggiunta -----------------------------------------------------------

  static String _cleanName(String raw) {
    final base = p.basename(raw.replaceAll('\\', '/')).trim();
    final runes = base.runes.toList();
    final cut = runes.length > kAttachmentMaxNameLength
        ? String.fromCharCodes(runes.take(kAttachmentMaxNameLength))
        : base;
    return cut.isEmpty ? 'Senza nome' : cut;
  }

  Future<AttachmentAddResult> _addFromStream(
    Stream<List<int>> source,
    String fileName, {
    String? folderId,
    int? maxBytes,
  }) async {
    final IngestResult result;
    try {
      // Budget dell'operazione (R-07) e limite per file: vale il minore.
      // ingestStream conta i byte durante la lettura, quindi un file
      // cresciuto dopo il controllo preliminare viene comunque fermato.
      final limit = maxBytes == null || maxBytes > _transfer.maxFileBytes
          ? _transfer.maxFileBytes
          : maxBytes;
      result = await _store.ingestStream(
        source: source,
        fileName: fileName,
        maxBytes: limit,
      );
    } on AttachmentTooLargeException {
      return AttachmentAddResult.tooLarge;
    } on AttachmentUnsupportedException {
      return AttachmentAddResult.unsupported;
    } catch (e) {
      debugPrint('AttachmentsNotifier: importazione fallita (${e.runtimeType})');
      return AttachmentAddResult.error;
    }

    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    await _dao.insert(
      AttachmentRow(
        id: _uuid.v4(),
        name: _cleanName(fileName),
        folderId: folderId,
        kind: result.kind.toWire(),
        mime: result.mime,
        sizeBytes: result.sizeBytes,
        sha256: result.sha256,
        isFavorite: false,
        isPinned: false,
        createdAt: now,
        updatedAt: now,
        deletedAt: null,
        // Prima il blob, poi la riga nel push di sync (contratto §1).
        uploadState: AttachmentUploadState.pending.value,
      ),
    );
    await refreshFromDb();
    unawaited(_transfer.pump());
    // Una sync garantisce che, se la capability del server non era ancora
    // nota, il pump riparta subito dopo (la riga parte solo a upload finito).
    if (mounted) _ref.read(syncProvider.notifier).onAttachmentsChanged();
    return AttachmentAddResult.added;
  }

  /// Aggiunge un file dal selettore di sistema. Selezione singola nella v1
  /// (il pulsante si ripete).
  Future<void> pickAndAdd(BuildContext context, {String? folderId}) async {
    // Le stringhe si leggono PRIMA di ogni await (context dopo await).
    final strings = AttachmentStrings.of(context);
    final AttachmentAddResult result;
    try {
      // Unica API del selettore verificata nel repo (vedi ImportService).
      final picked = await FilePicker.pickFile(
        dialogTitle: strings.addFile,
        type: FileType.custom,
        allowedExtensions: kAttachmentPickerExtensions,
      );
      if (picked == null) return;
      result = await _addFromStream(
        picked.readAsByteStream(),
        picked.name,
        folderId: folderId,
      );
    } catch (_) {
      if (context.mounted) {
        showAttachmentSnackBar(context, strings.genericError, isError: true);
      }
      return;
    }
    if (!context.mounted) return;
    switch (result) {
      case AttachmentAddResult.added:
        showAttachmentSnackBar(context, strings.addedCount(1));
        _warnIfServerOld(context, strings);
      case AttachmentAddResult.unsupported:
        showAttachmentSnackBar(
          context,
          strings.unsupportedFormat,
          isError: true,
        );
      case AttachmentAddResult.tooLarge:
        showAttachmentSnackBar(
          context,
          strings.tooLarge(strings.formatSize(_transfer.maxFileBytes)),
          isError: true,
        );
      case AttachmentAddResult.error:
        showAttachmentSnackBar(context, strings.genericError, isError: true);
    }
  }

  /// Messaggio informativo, una sola volta per sessione: con un server
  /// configurato ma senza `caps.attachments` il file resta locale (offline
  /// first) finché il server non viene aggiornato.
  void _warnIfServerOld(BuildContext context, AttachmentStrings strings) {
    if (_warnedServerOld) return;
    final sync = _ref.read(syncProvider.notifier);
    if (!_ref.read(syncProvider).isAuthenticated) return;
    if (sync.serverCaps?.has('attachments') == true) return;
    _warnedServerOld = true;
    showAttachmentSnackBar(context, strings.serverTooOld);
  }

  /// Alias esplicito per il drag & drop (stesso comportamento di [addFromPath]).
  Future<bool> addFromDroppedPath(
    String path, {
    String? folderId,
    int? maxBytes,
  }) => addFromPath(path, folderId: folderId, maxBytes: maxBytes);

  @override
  Future<bool> addFromPath(
    String path, {
    String? folderId,
    int? maxBytes,
  }) async {
    // Contratto AttachmentIngestor (ATT-02/R-10): se il percorso è
    // diventato un symlink dopo il gate del processor, non seguirlo.
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type != FileSystemEntityType.file) return false;
    final result = await _addFromStream(
      File(path).openRead(),
      p.basename(path),
      folderId: folderId,
      maxBytes: maxBytes,
    );
    return result == AttachmentAddResult.added;
  }

  // ---- mutazioni ----------------------------------------------------------

  Future<void> _mutate(
    String id,
    AttachmentRow Function(AttachmentRow row, int now) change,
  ) async {
    final row = await _dao.getById(id);
    if (row == null || row.isDeleted) return;
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    await _dao.update(change(row, now));
    await refreshFromDb();
    if (mounted) _ref.read(syncProvider.notifier).onAttachmentsChanged();
  }

  Future<void> rename(String id, String name) {
    final clean = name.trim();
    if (clean.isEmpty || clean.runes.length > kAttachmentMaxNameLength) {
      return Future<void>.value();
    }
    return _mutate(id, (r, now) => r.copyWith(name: clean, updatedAt: now));
  }

  Future<void> move(String id, String? folderId) => _mutate(
    id,
    (r, now) => r.copyWith(folderId: folderId, updatedAt: now),
  );

  Future<void> togglePin(String id) => _mutate(
    id,
    (r, now) => r.copyWith(isPinned: !r.isPinned, updatedAt: now),
  );

  Future<void> toggleFavorite(String id) => _mutate(
    id,
    (r, now) => r.copyWith(isFavorite: !r.isFavorite, updatedAt: now),
  );

  Future<void> delete(String id) async {
    await _transfer.cancel(id);
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    await _dao.softDelete(id, now);
    await PdfPositionStore.remove(id);
    await refreshFromDb();
    // Il file nello store resta fino al GC (può servire a un duplicato).
    if (mounted) _ref.read(syncProvider.notifier).onAttachmentsChanged();
  }

  /// "Riprova caricamento" per una riga rifiutata o rimasta in attesa.
  Future<void> retryUpload(String id) async {
    await _transfer.retryUpload(id);
    await refreshFromDb();
  }

  /// Avvio del download su richiesta dell'utente (apertura o "Riprova").
  Future<void> requestDownload(String id) =>
      _transfer.enqueueDownload(id, userInitiated: true);

  Future<void> cancelTransfer(String id) => _transfer.cancel(id);
}

final attachmentsProvider =
    StateNotifierProvider<AttachmentsNotifier, AttachmentsState>(
      (ref) => AttachmentsNotifier(ref),
    );

/// Mappa id → allegato, ricostruita solo quando cambia la lista. Le card
/// fanno `select((m) => m[id])`: come `notesByIdProvider`.
final attachmentsByIdProvider = Provider<Map<String, AttachmentModel>>((ref) {
  final items = ref.watch(attachmentsProvider.select((s) => s.items));
  return {for (final a in items) a.id: a};
});
