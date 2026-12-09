import '../../../core/database/attachments_dao.dart';

/// Tipo di allegato. In v1: PDF oppure immagine (JPEG/PNG/WebP/GIF).
enum AttachmentKind {
  pdf,
  image;

  /// Valore usato nel DB locale e nel DTO di sync (contratto §3.2).
  String toWire() => this == AttachmentKind.pdf ? 'pdf' : 'image';

  /// `null` se il valore non è riconosciuto (il chiamante decide come
  /// trattare la riga: non si inventa un tipo).
  static AttachmentKind? fromWire(String value) {
    switch (value) {
      case 'pdf':
        return AttachmentKind.pdf;
      case 'image':
        return AttachmentKind.image;
    }
    return null;
  }
}

/// Stato dell'upload del blob (colonna `upload_state`, contratto §7.1).
enum AttachmentUploadState {
  /// Il blob è sul server: nessun upload necessario.
  synced(0),

  /// Da caricare.
  pending(1),

  /// Rifiutato in modo permanente (413/415/422): ritentare o rimuovere.
  rejected(2);

  const AttachmentUploadState(this.value);
  final int value;

  static AttachmentUploadState fromValue(int value) {
    switch (value) {
      case 1:
        return AttachmentUploadState.pending;
      case 2:
        return AttachmentUploadState.rejected;
    }
    return AttachmentUploadState.synced;
  }
}

/// Modello di dominio di un allegato, usato da UI e provider. Entità
/// SEPARATA da [NoteModel]: nessun byte del file vive qui, solo i metadati.
/// Immutabile e con uguaglianza per valore, così `select` sulle card
/// ricostruisce solo ciò che è davvero cambiato.
class AttachmentModel {
  final String id;
  final String name;
  final String? folderId;
  final AttachmentKind kind;
  final String mime;
  final int sizeBytes;
  final String sha256;
  final bool isFavorite;
  final bool isPinned;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? deletedAt;
  final AttachmentUploadState uploadState;

  // Costruttore non `const`: [nameLower] è un `late final` con inizializzatore
  // (stessa scelta di NoteModel) e i campi data sono `DateTime`.
  AttachmentModel({
    required this.id,
    required this.name,
    required this.folderId,
    required this.kind,
    required this.mime,
    required this.sizeBytes,
    required this.sha256,
    required this.isFavorite,
    required this.isPinned,
    required this.createdAt,
    required this.updatedAt,
    required this.deletedAt,
    required this.uploadState,
  });

  /// Copia minuscola del nome per la ricerca, calcolata una volta per istanza
  /// (come `NoteModel.titleLower`): il modello è immutabile.
  late final String nameLower = name.toLowerCase();

  AttachmentModel copyWith({
    String? name,
    String? Function()? folderId,
    bool? isFavorite,
    bool? isPinned,
    DateTime? updatedAt,
    DateTime? Function()? deletedAt,
    AttachmentUploadState? uploadState,
  }) {
    return AttachmentModel(
      id: id,
      name: name ?? this.name,
      folderId: folderId != null ? folderId() : this.folderId,
      kind: kind,
      mime: mime,
      sizeBytes: sizeBytes,
      sha256: sha256,
      isFavorite: isFavorite ?? this.isFavorite,
      isPinned: isPinned ?? this.isPinned,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      deletedAt: deletedAt != null ? deletedAt() : this.deletedAt,
      uploadState: uploadState ?? this.uploadState,
    );
  }

  /// `null` se la riga ha un `kind` sconosciuto (versione futura del
  /// server): la riga resta nel DB ma non compare in lista.
  static AttachmentModel? fromRow(AttachmentRow row) {
    final kind = AttachmentKind.fromWire(row.kind);
    if (kind == null) return null;
    return AttachmentModel(
      id: row.id,
      name: row.name,
      folderId: row.folderId,
      kind: kind,
      mime: row.mime,
      sizeBytes: row.sizeBytes,
      sha256: row.sha256,
      isFavorite: row.isFavorite,
      isPinned: row.isPinned,
      createdAt: _dateFromMillis(row.createdAt),
      updatedAt: _dateFromMillis(row.updatedAt),
      deletedAt: row.deletedAt == null ? null : _dateFromMillis(row.deletedAt!),
      uploadState: AttachmentUploadState.fromValue(row.uploadState),
    );
  }

  /// Oltre ~275.760 anni `DateTime.fromMillisecondsSinceEpoch` lancia: una
  /// riga fuori scala (server ostile o DB di una versione precedente) non
  /// deve impedire il caricamento della lista.
  static DateTime _dateFromMillis(int ms) {
    const maxMillis = 8640000000000000;
    final clamped = ms < 0 ? 0 : (ms > maxMillis ? maxMillis : ms);
    return DateTime.fromMillisecondsSinceEpoch(clamped, isUtc: true).toLocal();
  }

  AttachmentRow toRow() {
    return AttachmentRow(
      id: id,
      name: name,
      folderId: folderId,
      kind: kind.toWire(),
      mime: mime,
      sizeBytes: sizeBytes,
      sha256: sha256,
      isFavorite: isFavorite,
      isPinned: isPinned,
      createdAt: createdAt.toUtc().millisecondsSinceEpoch,
      updatedAt: updatedAt.toUtc().millisecondsSinceEpoch,
      deletedAt: deletedAt?.toUtc().millisecondsSinceEpoch,
      uploadState: uploadState.value,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AttachmentModel &&
          other.id == id &&
          other.name == name &&
          other.folderId == folderId &&
          other.kind == kind &&
          other.mime == mime &&
          other.sizeBytes == sizeBytes &&
          other.sha256 == sha256 &&
          other.isFavorite == isFavorite &&
          other.isPinned == isPinned &&
          other.createdAt == createdAt &&
          other.updatedAt == updatedAt &&
          other.deletedAt == deletedAt &&
          other.uploadState == uploadState;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    folderId,
    kind,
    mime,
    sizeBytes,
    sha256,
    isFavorite,
    isPinned,
    createdAt,
    updatedAt,
    deletedAt,
    uploadState,
  );
}
