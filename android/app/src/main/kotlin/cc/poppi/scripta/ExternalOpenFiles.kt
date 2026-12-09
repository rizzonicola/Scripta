package cc.poppi.scripta

/**
 * Nome con cui materializzare in cache un documento ricevuto da "Apri con".
 *
 * Il provider può non fornire un nome, oppure fornirne uno con separatori di
 * percorso. Il file locale deve comunque avere un'estensione riconosciuta dal
 * lato Dart, che distingue note e allegati dal nome. La lunghezza resta sotto
 * i limiti del filesystem anche con caratteri multibyte.
 */
internal fun fileNameFor(displayName: String?, mimeType: String?): String {
    val cleaned = displayName
        ?.substringAfterLast('/')
        ?.substringAfterLast('\\')
        ?.filter { !Character.isISOControl(it) }
        ?.trim()
        ?.trimEnd('.')
        ?.take(60)
        ?.takeUnless { it.isEmpty() || it == "." || it == ".." }
        ?: "document"

    val dot = cleaned.lastIndexOf('.')
    val currentExtension = if (dot > 0) cleaned.substring(dot + 1).lowercase() else ""
    if (currentExtension in knownExtensions) return cleaned

    val extension = when (mimeType) {
        "text/markdown", "text/x-markdown" -> "md"
        "text/plain" -> "txt"
        "application/pdf" -> "pdf"
        "image/jpeg" -> "jpg"
        "image/png" -> "png"
        "image/webp" -> "webp"
        "image/gif" -> "gif"
        else -> return cleaned
    }
    return "$cleaned.$extension"
}

// Allineato a importableExtensions e kAttachmentExtensionToMime del lato Dart:
// il nome materializzato decide se il file diventa una nota o un allegato.
private val knownExtensions = setOf(
    "md",
    "markdown",
    "txt",
    "pdf",
    "jpg",
    "jpeg",
    "png",
    "webp",
    "gif",
)
