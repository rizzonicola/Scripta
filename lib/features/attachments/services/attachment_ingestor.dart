/// Interfaccia sottile per aggiungere un file locale come allegato.
///
/// Usata da `ExternalOpenProcessor` (drag & drop / apertura esterna): così il
/// processor non dipende da Riverpod né dal provider degli allegati, ed è
/// testabile con un fake.
abstract interface class AttachmentIngestor {
  /// Importa il file a [path] come allegato nella cartella [folderId]
  /// (`null` = radice). `true` se aggiunto, `false` se non supportato, troppo
  /// grande o in errore.
  Future<bool> addFromPath(String path, {String? folderId});
}
