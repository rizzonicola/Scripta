package cc.poppi.scripta

import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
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
    }
}
