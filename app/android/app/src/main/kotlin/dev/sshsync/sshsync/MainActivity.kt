package dev.sshsync.sshsync

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

// FlutterFragmentActivity is required by the biometric prompt.
//
// The Flutter engine (and with it the Dart isolate that holds every SSH
// socket) belongs to the process, not to this Activity. By default Flutter
// destroys the engine together with the Activity, so swiping the app out of
// recents closed every session even though the foreground service kept the
// process alive. Here the engine is kept in FlutterEngineCache and a new
// Activity attaches to it again. It is released when the Activity finishes
// with no SSH session open, which keeps the old behaviour (a fresh, locked
// start) whenever there is nothing to keep alive.
class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val ENGINE_ID = "main"

        // Set from Dart while at least one SSH session is open.
        @Volatile private var keepEngine = false

        // The last FLAG_SECURE request, applied again to a new Activity's
        // window when it attaches to the running engine.
        @Volatile private var secure = false

        // Counts Activities attached to the engine; only the latest one may
        // clear the channel or release the engine, in case an old one is
        // destroyed after a new one has attached.
        private var attached = 0
    }

    private var channel: MethodChannel? = null
    private var generation = 0

    override fun provideFlutterEngine(context: Context): FlutterEngine {
        val cache = FlutterEngineCache.getInstance()
        cache.get(ENGINE_ID)?.let { return it }
        // Plugins are registered by the engine itself (automaticallyRegisterPlugins).
        val engine = FlutterEngine(context.applicationContext)
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        cache.put(ENGINE_ID, engine)
        return engine
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        generation = ++attached
        applySecure()
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "sshsync/platform")
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                // Blocks screenshots and blanks the app in the recents view.
                "setSecure" -> {
                    secure = call.arguments as Boolean
                    applySecure()
                    result.success(null)
                }
                // Keep the engine (and the sessions in it) when this Activity
                // is destroyed, e.g. swiped out of recents.
                "keepEngine" -> {
                    keepEngine = call.arguments as Boolean
                    result.success(null)
                }
                // Copies text flagged as sensitive so Android 13+ does not
                // show it in the clipboard preview.
                "copySensitive" -> {
                    val clip = ClipData.newPlainText("secret", call.arguments as String)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                        clip.description.extras = PersistableBundle().apply {
                            putBoolean(
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
                                    ClipDescription.EXTRA_IS_SENSITIVE
                                else "android.content.extra.IS_SENSITIVE",
                                true
                            )
                        }
                    }
                    (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager)
                        .setPrimaryClip(clip)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        // The engine outlives this Activity: don't leave it a handler that
        // points at this Activity's window.
        if (generation == attached) channel?.setMethodCallHandler(null)
        channel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        val release = isFinishing && !isChangingConfigurations && !keepEngine &&
            generation == attached
        super.onDestroy()
        if (release) {
            FlutterEngineCache.getInstance().get(ENGINE_ID)?.let {
                FlutterEngineCache.getInstance().remove(ENGINE_ID)
                it.destroy()
            }
        }
    }

    private fun applySecure() {
        if (secure) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
    }
}
