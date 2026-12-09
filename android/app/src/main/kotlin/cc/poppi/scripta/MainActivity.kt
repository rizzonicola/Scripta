package cc.poppi.scripta

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val externalOpenExecutor = Executors.newSingleThreadExecutor()
    private val pendingExternalOpenPaths = mutableListOf<String>()
    private var externalOpenChannel: MethodChannel? = null
    private var dartIsReady = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Un cambio di configurazione o un ripristino del processo non deve
        // importare di nuovo un documento già aperto.
        if (savedInstanceState == null) {
            // La cache può contenere copie grandi: la pulizia resta fuori dal
            // thread principale e precede la copia del nuovo intent (executor
            // a thread singolo).
            externalOpenExecutor.execute {
                File(cacheDir, EXTERNAL_OPEN_DIR).deleteRecursively()
            }
            receiveExternalOpen(intent)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        receiveExternalOpen(intent)
    }

    override fun onDestroy() {
        // Le copie già accodate possono terminare; non ne partono altre.
        externalOpenExecutor.shutdown()
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // Con targetSdk 36+ i flag legacy di SystemChrome sono ignorati:
        // l'API WindowInsets resta l'unico modo per nascondere davvero le
        // barre di sistema. Usata dal viewer a schermo intero.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "io.github.scripta/system_ui",
        ).setMethodCallHandler { call, result ->
            if (call.method != "setImmersive") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val controller = WindowCompat.getInsetsController(window, window.decorView)
            if (call.arguments == true) {
                // Anche su Android < 15 il viewer deve occupare l'area delle
                // barre: altrimenti, nascosta la barra di stato, resta la
                // striscia colorata della finestra. Su 15+ è già edge-to-edge.
                WindowCompat.setDecorFitsSystemWindows(window, false)
                controller.systemBarsBehavior =
                    WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                controller.hide(WindowInsetsCompat.Type.systemBars())
            } else {
                WindowCompat.setDecorFitsSystemWindows(window, true)
                controller.show(WindowInsetsCompat.Type.systemBars())
            }
            result.success(null)
        }

        externalOpenChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "io.github.scripta/external_open",
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "ready" -> {
                        // Da questo momento il Dart ha registrato il suo handler:
                        // gli eventi successivi possono essere consegnati subito.
                        // Quelli arrivati durante il launch vengono restituiti.
                        dartIsReady = true
                        val paths = pendingExternalOpenPaths.toList()
                        pendingExternalOpenPaths.clear()
                        result.success(paths)
                    }
                    "release" -> {
                        // Il Dart ha finito di elaborare le copie: si possono
                        // eliminare, senza aspettare il prossimo avvio.
                        val paths = call.arguments as? List<*>
                        if (!externalOpenExecutor.isShutdown) {
                            externalOpenExecutor.execute { releaseExternalOpen(paths) }
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    /// Materializza in cache i documenti ricevuti da "Apri con Scripta".
    ///
    /// Gli altri processi passano URI `content://` temporanei, che il lato
    /// Dart non può leggere come File: vanno copiati mentre il permesso
    /// concesso con l'intent è ancora valido.
    private fun receiveExternalOpen(intent: Intent?) {
        if (intent?.action != Intent.ACTION_VIEW) return

        val uris = LinkedHashSet<Uri>()
        intent.data?.let(uris::add)
        intent.clipData?.let { clip ->
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i).uri?.let(uris::add)
            }
        }
        if (uris.isEmpty()) return

        externalOpenExecutor.execute {
            var remaining = MAX_EXTERNAL_OPEN_BYTES
            var hasFailure = false
            val paths = mutableListOf<String>()
            for (uri in uris) {
                if (remaining <= 0) {
                    hasFailure = true
                    break
                }
                val path = copyToCache(uri, remaining)
                if (path == null) {
                    hasFailure = true
                    continue
                }
                remaining -= File(path).length()
                paths.add(path)
            }
            if (hasFailure) paths.add(FAILED_EXTERNAL_OPEN_PATH)
            if (paths.isEmpty()) return@execute
            runOnUiThread {
                if (!isDestroyed) deliverExternalOpen(paths)
            }
        }
    }

    private fun deliverExternalOpen(paths: List<String>) {
        val channel = externalOpenChannel
        if (dartIsReady && channel != null) {
            // invokeMethod è asincrono: gli errori arrivano al Result, non con
            // un'eccezione sincrona. In caso di canale già staccato i percorsi
            // restano in attesa.
            channel.invokeMethod("open", paths, object : MethodChannel.Result {
                override fun success(result: Any?) = Unit

                override fun error(
                    errorCode: String,
                    errorMessage: String?,
                    errorDetails: Any?,
                ) {
                    pendingExternalOpenPaths.addAll(paths)
                }

                override fun notImplemented() {
                    pendingExternalOpenPaths.addAll(paths)
                }
            })
        } else {
            pendingExternalOpenPaths.addAll(paths)
        }
    }

    /// Elimina solo le copie create da [copyToCache]. I percorsi che non sono
    /// figli diretti della cache di "Apri con" vengono ignorati.
    private fun releaseExternalOpen(paths: List<*>?) {
        val directory = try {
            File(cacheDir, EXTERNAL_OPEN_DIR).canonicalFile
        } catch (_: IOException) {
            return
        }
        paths?.filterIsInstance<String>()?.forEach { path ->
            try {
                val file = File(path).canonicalFile
                if (file.parentFile == directory) file.delete()
            } catch (_: Exception) {
                // Percorso non più valido: niente da eliminare.
            }
        }
    }

    private fun copyToCache(uri: Uri, maxBytes: Long): String? {
        if (uri.scheme == "file") {
            val path = uri.path ?: return null
            return path.takeIf { File(it).length() <= maxBytes }
        }

        var partial: File? = null
        return try {
            val mimeType = contentResolver.getType(uri)
            val displayName = contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst() && !cursor.isNull(0)) {
                    cursor.getString(0)
                } else {
                    null
                }
            }
            val directory = File(cacheDir, EXTERNAL_OPEN_DIR).apply { mkdirs() }
            val target = uniqueFile(directory, fileNameFor(displayName, mimeType))
            partial = target
            val limit = minOf(MAX_EXTERNAL_OPEN_BYTES, maxBytes)

            val input = contentResolver.openInputStream(uri)
                ?: throw IOException("Unreadable document")
            input.use { stream ->
                target.outputStream().use { output ->
                    val buffer = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        val read = stream.read(buffer)
                        if (read < 0) break
                        total += read
                        if (total > limit) {
                            throw IOException("Document too large")
                        }
                        output.write(buffer, 0, read)
                    }
                }
            }

            target.absolutePath
        } catch (_: Exception) {
            // Un documento illeggibile non deve impedire l'apertura degli altri.
            partial?.delete()
            null
        }
    }

    private fun uniqueFile(directory: File, name: String): File {
        var candidate = File(directory, name)
        val dot = name.lastIndexOf('.')
        val base = if (dot > 0) name.substring(0, dot) else name
        val extension = if (dot > 0) name.substring(dot) else ""
        var index = 2
        while (candidate.exists()) {
            candidate = File(directory, "$base ($index)$extension")
            index++
        }
        return candidate
    }

    private companion object {
        const val EXTERNAL_OPEN_DIR = "external_open"

        // Limite di sicurezza per una richiesta "Apri con": vale per il
        // singolo documento e per il totale della ClipData, così un provider
        // non può riempire la cache con uno stream senza fine o con molti URI.
        // Resta sopra il limite predefinito degli allegati.
        const val MAX_EXTERNAL_OPEN_BYTES = 256L * 1024 * 1024

        // Percorso inesistente: il lato Dart lo tratta come apertura fallita e
        // mostra il messaggio già esistente, senza un nuovo metodo sul canale.
        const val FAILED_EXTERNAL_OPEN_PATH = "/__scripta_external_open_failed__"
    }
}
