/// Eccezioni tipizzate dello store e dei trasferimenti degli allegati.
/// Non contengono mai il nome del file dell'utente (privacy: niente nomi
/// nei log).
sealed class AttachmentException implements Exception {
  const AttachmentException(this.message);
  final String message;

  @override
  String toString() => '$runtimeType: $message';
}

/// Il file supera il limite di dimensione consentito.
class AttachmentTooLargeException extends AttachmentException {
  const AttachmentTooLargeException(this.maxBytes)
    : super('File troppo grande');
  final int maxBytes;
}

/// Formato non ammesso, firma dei byte non riconosciuta o estensione
/// incoerente con il contenuto.
class AttachmentUnsupportedException extends AttachmentException {
  const AttachmentUnsupportedException() : super('Formato non supportato');
}

/// Dimensione o hash del file scaricato non coincidono con i metadati.
class AttachmentCorruptedException extends AttachmentException {
  const AttachmentCorruptedException() : super('File danneggiato');
}

/// Lo sha256 non è un esadecimale minuscolo di 64 caratteri: non si
/// costruisce mai alcun percorso con un valore non validato.
class AttachmentInvalidShaException extends AttachmentException {
  const AttachmentInvalidShaException() : super('Hash non valido');
}
