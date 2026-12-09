/// Politica di scaricamento automatico degli allegati (preferenza SOLO
/// locale: non fa parte delle impostazioni sincronizzate col server).
/// L'apertura manuale di un allegato scarica sempre, qualunque sia il valore.
enum AttachmentAutoDownload {
  /// Mai: i file si scaricano al primo tocco.
  never,

  /// Solo file piccoli (≤ 5 MiB). Predefinito.
  small,

  /// Sempre, tutti i file.
  always,
}
