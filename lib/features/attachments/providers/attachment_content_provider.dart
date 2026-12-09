import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/attachment_model.dart';
import '../services/attachment_transfer_service.dart';
import 'attachment_services_provider.dart';
import 'attachments_provider.dart';

/// Stato del CONTENUTO di un allegato per il visualizzatore.
sealed class AttachmentContentState {
  const AttachmentContentState();
}

/// Il file è nello store locale: si può aprire.
final class ContentReady extends AttachmentContentState {
  const ContentReady(this.file);
  final File file;
}

/// Download in corso.
final class ContentDownloading extends AttachmentContentState {
  const ContentDownloading(this.done, this.total);
  final int done;
  final int total;
}

/// Non scaricato e senza connessione/sessione utilizzabile.
final class ContentMissingOffline extends AttachmentContentState {
  const ContentMissingOffline();
}

/// `blob_not_found`: il server non ha il file.
final class ContentMissingOnServer extends AttachmentContentState {
  const ContentMissingOnServer();
}

/// Dimensione o hash non coincidono dopo il nuovo tentativo.
final class ContentCorrupted extends AttachmentContentState {
  const ContentCorrupted();
}

final class ContentError extends AttachmentContentState {
  const ContentError(this.message);
  final String message;
}

/// Riga con `upload_state != synced` e senza file locale (caso raro: lo
/// store è stato svuotato prima del caricamento).
final class ContentNotAvailableYet extends AttachmentContentState {
  const ContentNotAvailableYet();
}

/// Stato derivato (puro) del contenuto di [id]: legge l'allegato, i file
/// disponibili e l'avanzamento dei trasferimenti da [attachmentsProvider].
/// Ricalcolato solo quando cambia uno di questi dati.
final attachmentContentProvider = Provider.autoDispose
    .family<AttachmentContentState, String>((ref, id) {
      final model = ref.watch(attachmentsByIdProvider.select((m) => m[id]));
      final transfer = ref.watch(
        attachmentsProvider.select((s) => s.transfers[id]),
      );
      if (model == null) return const ContentError('not_found');

      final available = ref.watch(
        attachmentsProvider.select((s) => s.availableShas.contains(model.sha256)),
      );
      if (available) {
        final file = ref
            .read(attachmentStoreProvider)
            .fileForIfResolved(model.sha256);
        if (file != null) return ContentReady(file);
      }

      if (transfer != null) {
        switch (transfer.error) {
          case null:
            if (transfer.direction == TransferDirection.download) {
              return ContentDownloading(transfer.bytesDone, transfer.bytesTotal);
            }
          case TransferError.network:
            return const ContentMissingOffline();
          case TransferError.missingOnServer:
            return const ContentMissingOnServer();
          case TransferError.corrupted:
            return const ContentCorrupted();
          case TransferError.rejected:
          case TransferError.quota:
          case TransferError.other:
            return const ContentError('transfer');
        }
      }

      if (model.uploadState != AttachmentUploadState.synced) {
        return const ContentNotAvailableYet();
      }
      // Nessuna attività registrata: la richiesta di download è appena
      // partita (openAttachment); se non può partire il servizio segnala
      // subito "nessuna connessione".
      return ContentDownloading(0, model.sizeBytes);
    });
