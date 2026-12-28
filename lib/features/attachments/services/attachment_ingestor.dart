/// Interfaccia sottile per aggiungere un file locale come allegato.
///
/// Usata da `ExternalOpenProcessor` (drag & drop / apertura esterna): così il
/// processor non dipende da Riverpod né dal provider degli allegati, ed è
/// testabile con un fake.
///
/// Contratto di sicurezza (ATT-02): il processor ha già verificato che il
/// percorso non sia un symlink verso fuori dall'albero scelto senza conferma
/// dell'utente. L'implementazione non deve aggirare quel controllo: se il
/// percorso è diventato un link nel frattempo (TOCTOU) o non è un file
/// regolare, deve rifiutare invece di seguire il link in silenzio.
abstract interface class AttachmentIngestor {
  /// Importa il file a [path] come allegato nella cartella [folderId]
  /// (`null` = radice). `true` se aggiunto, `false` se non supportato, troppo
  /// grande o in errore.
  ///
  /// [maxBytes] è il budget residuo dell'operazione complessiva (R-07): se
  /// presente, l'implementazione deve rifiutare un file che lo supera
  /// DURANTE la lettura (non fidandosi della dimensione misurata prima,
  /// che può crescere tra controllo e ingest), in aggiunta ai propri
  /// limiti per singolo file.
  Future<bool> addFromPath(String path, {String? folderId, int? maxBytes});
}
