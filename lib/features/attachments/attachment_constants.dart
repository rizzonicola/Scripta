import 'models/attachment_model.dart';

/// Costanti del modulo allegati (PDF e immagini). Allineate al contratto
/// `attachments-v1` (§2.2, §4.6, §7): se il server annuncia valori diversi
/// in `GET /api/v1/blobs/config`, vincono quelli del server.

/// MIME ammessi in v1. SVG, HEIC/HEIF, AVIF, TIFF e BMP NON sono supportati.
const Set<String> kAttachmentAllowedMimes = {
  'application/pdf',
  'image/jpeg',
  'image/png',
  'image/webp',
  'image/gif',
};

/// Estensione (minuscola, senza punto) -> MIME.
const Map<String, String> kAttachmentExtensionToMime = {
  'pdf': 'application/pdf',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'png': 'image/png',
  'webp': 'image/webp',
  'gif': 'image/gif',
};

/// Soglia dell'auto-download "solo file piccoli" (impostazione locale).
const int kAttachmentAutoDownloadSmallBytes = 5 * 1024 * 1024;

/// Limite per file usato finché il server non comunica `max_file_bytes`.
const int kAttachmentMaxBytesFallback = 100 * 1024 * 1024;

/// Dimensione predefinita del blocco di upload (il server può suggerirne
/// una diversa; il client non supera comunque 4 MiB).
const int kAttachmentChunkBytesDefault = 4 * 1024 * 1024;

/// Lunghezza massima del nome file (in caratteri), come nel contratto §3.2.
const int kAttachmentMaxNameLength = 255;

/// Elenco delle estensioni accettate dal selettore file.
List<String> get kAttachmentPickerExtensions =>
    kAttachmentExtensionToMime.keys.toList(growable: false);

/// MIME dedotto dall'estensione del nome file; `null` se non supportato.
String? mimeForFileName(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot == name.length - 1) return null;
  return kAttachmentExtensionToMime[name.substring(dot + 1).toLowerCase()];
}

/// Tipo di allegato corrispondente a un MIME ammesso; `null` altrimenti.
AttachmentKind? kindForMime(String mime) {
  if (!kAttachmentAllowedMimes.contains(mime)) return null;
  return mime == 'application/pdf' ? AttachmentKind.pdf : AttachmentKind.image;
}
