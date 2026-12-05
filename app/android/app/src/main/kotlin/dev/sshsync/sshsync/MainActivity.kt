package dev.sshsync.sshsync

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// FlutterFragmentActivity is required by the biometric prompt.
class MainActivity : FlutterFragmentActivity() {
    private val handler = Handler(Looper.getMainLooper())
    private var pendingClear: Runnable? = null
    private var clipListener: ClipboardManager.OnPrimaryClipChangedListener? = null

    private val clipboard get() = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager

    private fun cancelClear() {
        pendingClear?.let { handler.removeCallbacks(it) }
        pendingClear = null
        clipListener?.let { clipboard.removePrimaryClipChangedListener(it) }
        clipListener = null
    }

    // Clears a copied secret after [delayMs] without reading the clipboard
    // first: from the background Android 10+ won't let the app read it, so a
    // read-then-clear never cleared anything once you switched apps to paste.
    // If something else is copied meanwhile and we can see it, keep it.
    private fun clearLater(secret: String, delayMs: Long) {
        val cm = clipboard
        val listener = ClipboardManager.OnPrimaryClipChangedListener {
            val now = try { cm.primaryClip?.getItemAt(0)?.text?.toString() } catch (e: Exception) { null }
            if (now != null && now != secret) cancelClear()
        }
        clipListener = listener
        cm.addPrimaryClipChangedListener(listener)
        val clear = Runnable {
            cancelClear()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                cm.clearPrimaryClip()
            } else {
                cm.setPrimaryClip(ClipData.newPlainText("", ""))
            }
        }
        pendingClear = clear
        handler.postDelayed(clear, delayMs)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "sshsync/platform")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Blocks screenshots and blanks the app in the recents view.
                    "setSecure" -> {
                        if (call.arguments as Boolean) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        }
                        result.success(null)
                    }
                    // Copies text flagged as sensitive so Android 13+ does not
                    // show it in the clipboard preview, and clears it after 30 s.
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
                        cancelClear()
                        clipboard.setPrimaryClip(clip)
                        clearLater(call.arguments as String, 30_000L)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
