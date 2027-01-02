package cc.poppi.scripta

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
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
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicInteger

class MainActivity : FlutterActivity() {
    private val externalOpenExecutor = Executors.newSingleThreadExecutor()
    private val pendingExternalOpenPaths = mutableListOf<String>()
    private var externalOpenChannel: MethodChannel? = null
    private var dartIsReady = false

    // Risultati MethodChannel in attesa del prompt ACCESS_LOCAL_NETWORK:
    // più chiamate Dart concorrenti condividono un solo prompt di sistema.
    private val pendingLocalNetworkResults = mutableListOf<MethodChannel.Result>()

    // Intent in coda/in copia (R-03): l'executor seriale senza tetto
    // accodava lavoro illimitato da intent ripetuti. Oltre il tetto il
    // nuovo intent viene rifiutato prima di copiare qualsiasi byte.
    private val queuedExternalOpenIntents = AtomicInteger(0)

    // Ultimo avviso di rifiuto consegnato a Dart: gli intent rifiutati in
    // raffica non devono diventare picker a raffica.
    @Volatile
    private var lastExternalOpenFailureAt = 0L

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

    private fun hasLocalNetworkPermission(): Boolean =
        Build.VERSION.SDK_INT < 37 ||
            checkSelfPermission(ACCESS_LOCAL_NETWORK) ==
                PackageManager.PERMISSION_GRANTED

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != LOCAL_NETWORK_REQUEST_CODE) return
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        val results = pendingLocalNetworkResults.toList()
        pendingLocalNetworkResults.clear()
        results.forEach { it.success(granted) }
    }

    override fun onDestroy() {
        // Prompt ACCESS_LOCAL_NETWORK ancora aperto: i Result in
        // attesa vanno risolti (negato), altrimenti il Future Dart
        // resta pendente per sempre. Stesso pattern copia-e-svuota
        // di onRequestPermissionsResult, così nessun Result viene
        // risolto due volte.
        val results = pendingLocalNetworkResults.toList()
        pendingLocalNetworkResults.clear()
        results.forEach { it.success(false) }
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

        // Permesso di rete locale (Android 17, targetSdk 37): senza,
        // la Local Network Protection lascia in timeout ogni
        // connessione verso la LAN. checkPermission non mostra UI;
        // requestPermission mostra il prompt di sistema. Sotto API 37
        // l'accesso locale è implicito in INTERNET: sempre concesso.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "io.github.scripta/local_network",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "checkPermission" -> result.success(hasLocalNetworkPermission())
                "requestPermission" -> {
                    if (hasLocalNetworkPermission()) {
                        result.success(true)
                    } else {
                        val first = pendingLocalNetworkResults.isEmpty()
                        pendingLocalNetworkResults.add(result)
                        if (first) {
                            requestPermissions(
                                arrayOf(ACCESS_LOCAL_NETWORK),
                                LOCAL_NETWORK_REQUEST_CODE,
                            )
                        }
                    }
                }
                else -> result.notImplemented()
            }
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
                // Tetto al numero di documenti per intent (ATT-11): una
                // ClipData enorme non deve tradursi in lavoro illimitato.
                if (uris.size >= MAX_EXTERNAL_OPEN_URIS) break
                clip.getItemAt(i).uri?.let(uris::add)
            }
        }
        if (uris.isEmpty()) return

        // Tetto alla coda (R-03): un'app che invia ACTION_VIEW a raffica
        // non deve accodare copie senza limite dietro l'executor seriale.
        if (queuedExternalOpenIntents.incrementAndGet() >
            MAX_QUEUED_EXTERNAL_OPEN_INTENTS
        ) {
            queuedExternalOpenIntents.decrementAndGet()
            deliverExternalOpenFailureThrottled()
            return
        }
        try {
            externalOpenExecutor.execute {
                try {
                    copyAndDeliverExternalOpen(uris)
                } finally {
                    queuedExternalOpenIntents.decrementAndGet()
                }
            }
        } catch (_: RejectedExecutionException) {
            queuedExternalOpenIntents.decrementAndGet()
        }
    }

    private fun copyAndDeliverExternalOpen(uris: Set<Uri>) {
        // Budget complessivo della cache (R-03), non solo per intent: le
        // copie già presenti (in attesa di Dart o di release) contano, così
        // intent ripetuti da 256 MiB non riempiono la cache a piacere.
        // Copie e release girano sullo stesso executor seriale, quindi
        // l'uso misurato qui resta valido per tutto l'intent.
        val directory = File(cacheDir, EXTERNAL_OPEN_DIR)
        val existing = directory.listFiles()?.filter { it.isFile } ?: emptyList()
        var cacheRemaining = MAX_EXTERNAL_OPEN_CACHE_BYTES -
            existing.sumOf { it.length() }
        var filesRemaining = MAX_EXTERNAL_OPEN_CACHE_FILES - existing.size

        var remaining = MAX_EXTERNAL_OPEN_BYTES
        var hasFailure = false
        val paths = mutableListOf<String>()
        for (uri in uris) {
            val budget = minOf(remaining, cacheRemaining)
            if (budget <= 0 || filesRemaining <= 0) {
                hasFailure = true
                break
            }
            val path = copyToCache(uri, budget)
            if (path == null) {
                hasFailure = true
                continue
            }
            val copied = File(path).length()
            remaining -= copied
            cacheRemaining -= copied
            filesRemaining--
            paths.add(path)
        }
        if (hasFailure) paths.add(FAILED_EXTERNAL_OPEN_PATH)
        if (paths.isEmpty()) return
        runOnUiThread {
            if (!isDestroyed) deliverExternalOpen(paths)
        }
    }

    /// Consegna il percorso sentinella di fallimento, al massimo una volta
    /// ogni [FAILURE_NOTICE_INTERVAL_MS]: il rifiuto per coda/cache piena
    /// deve essere visibile ma non diventare esso stesso spam di picker.
    private fun deliverExternalOpenFailureThrottled() {
        val now = System.currentTimeMillis()
        if (now - lastExternalOpenFailureAt < FAILURE_NOTICE_INTERVAL_MS) return
        lastExternalOpenFailureAt = now
        runOnUiThread {
            if (!isDestroyed) {
                deliverExternalOpen(listOf(FAILED_EXTERNAL_OPEN_PATH))
            }
        }
    }

    private fun enqueuePending(paths: List<String>) {
        // Coda limitata (ATT-11/14): intent ripetuti non devono accumulare
        // picker senza tetto mentre Dart non è pronto. I percorsi scartati
        // portano con sé le copie in cache (R-03): lasciarle orfane fino
        // al prossimo cold start vanificava il cap.
        val room = MAX_PENDING_EXTERNAL_OPEN_PATHS - pendingExternalOpenPaths.size
        if (room > 0) pendingExternalOpenPaths.addAll(paths.take(room))
        val dropped = if (room > 0) paths.drop(room) else paths
        if (dropped.isNotEmpty()) {
            try {
                externalOpenExecutor.execute { releaseExternalOpen(dropped) }
            } catch (_: RejectedExecutionException) {
                releaseExternalOpen(dropped)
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
                    enqueuePending(paths)
                }

                override fun notImplemented() {
                    enqueuePending(paths)
                }
            })
        } else {
            enqueuePending(paths)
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
        // Solo content:// (ATT-11): un file:// verrebbe letto in place da un
        // percorso scelto dall'app chiamante, senza copia né verifica; su
        // Android moderno è anche un pattern deprecato per i mittenti.
        if (uri.scheme != "content") return null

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
        // Stringa letterale, non Manifest.permission: il permesso esiste
        // solo da API 37 e il nome deve restare valido anche compilando
        // o girando su versioni precedenti.
        const val ACCESS_LOCAL_NETWORK = "android.permission.ACCESS_LOCAL_NETWORK"
        const val LOCAL_NETWORK_REQUEST_CODE = 4101

        const val EXTERNAL_OPEN_DIR = "external_open"

        // Limite di sicurezza per una richiesta "Apri con": vale per il
        // singolo documento e per il totale della ClipData, così un provider
        // non può riempire la cache con uno stream senza fine o con molti URI.
        // Resta sopra il limite predefinito degli allegati.
        const val MAX_EXTERNAL_OPEN_BYTES = 256L * 1024 * 1024

        // Documenti massimi per singolo intent e percorsi massimi in coda.
        const val MAX_EXTERNAL_OPEN_URIS = 100
        const val MAX_PENDING_EXTERNAL_OPEN_PATHS = 200

        // Intent contemporaneamente in coda/in copia sull'executor (R-03).
        const val MAX_QUEUED_EXTERNAL_OPEN_INTENTS = 4

        // Budget COMPLESSIVO della cache "Apri con" (R-03): copie in
        // attesa di elaborazione/release incluse. Due intent pieni da
        // 256 MiB, oppure 200 file piccoli, poi si rifiuta finché Dart
        // non rilascia.
        const val MAX_EXTERNAL_OPEN_CACHE_BYTES = 512L * 1024 * 1024
        const val MAX_EXTERNAL_OPEN_CACHE_FILES = 200

        // Intervallo minimo tra due avvisi di rifiuto consegnati a Dart.
        const val FAILURE_NOTICE_INTERVAL_MS = 10_000L

        // Percorso inesistente: il lato Dart lo tratta come apertura fallita e
        // mostra il messaggio già esistente, senza un nuovo metodo sul canale.
        const val FAILED_EXTERNAL_OPEN_PATH = "/__scripta_external_open_failed__"
    }
}
