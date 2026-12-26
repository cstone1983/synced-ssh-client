package dev.sshsync.sshsync

import android.annotation.SuppressLint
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
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.SecureRandom
import java.security.interfaces.RSAPrivateCrtKey
import java.security.spec.RSAKeyGenParameterSpec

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
                    val text = call.arguments as String
                    SecretClipboard.cancel()
                    SecretClipboard.manager(this).setPrimaryClip(clip)
                    SecretClipboard.clearLater(applicationContext, text, 30_000L)
                    result.success(null)
                }
                // Drops fingerprint unlock's key; see BiometricKey.
                "forgetBiometricKey" -> {
                    try {
                        BiometricKey.forget(applicationContext)
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("forget_failed", e.javaClass.simpleName, null)
                    }
                }
                // RSA key generation with the platform's native crypto
                // (BoringSSL), which takes a second or two where pure Dart
                // takes up to a minute on a phone. Runs off the main thread.
                // The key never leaves the process; Dart checks the numbers.
                "generateRsa" -> {
                    val bits = call.arguments as Int
                    val main = Handler(Looper.getMainLooper())
                    Thread {
                        try {
                            val gen = KeyPairGenerator.getInstance("RSA")
                            gen.initialize(RSAKeyGenParameterSpec(bits, RSAKeyGenParameterSpec.F4), SecureRandom())
                            val k = gen.generateKeyPair().private as RSAPrivateCrtKey
                            fun b(x: BigInteger) = x.toByteArray()
                            val out = mapOf(
                                "n" to b(k.modulus),
                                "e" to b(k.publicExponent),
                                "d" to b(k.privateExponent),
                                "p" to b(k.primeP),
                                "q" to b(k.primeQ),
                            )
                            main.post { result.success(out) }
                        } catch (e: Exception) {
                            main.post { result.error("rsa_failed", e.javaClass.simpleName, null) }
                        }
                    }.start()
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

// Deletes what fingerprint unlock keeps on the phone: the Keystore key and the
// vault key it sealed. flutter_secure_storage holds both (the store named
// "sshsync_bio" in platform.dart, names as in version 11.2), but it can't
// delete a key that Android has invalidated, not even to make a new one,
// unless it may also delete good keys whenever anything goes wrong.
//
// It also leaves the plugin's two markers for how the store is sealed, which
// it otherwise writes on first use. Finding none, it takes a new store for an
// old one to convert, and after converting it keeps the opened cipher in
// memory: every unlock until the app next starts would then need no finger.
private object BiometricKey {
    private const val STORE = "sshsync_bio"

    @SuppressLint("ApplySharedPref") // must be on disk before the new key is made
    fun forget(context: Context) {
        KeyStore.getInstance("AndroidKeyStore").apply {
            load(null)
            deleteEntry("${context.packageName}.FlutterSecureStoragePluginKey.$STORE")
        }
        fun prefs(name: String) = context.getSharedPreferences(name, Context.MODE_PRIVATE).edit()
        prefs(STORE).clear().commit()
        prefs("FlutterSecureKeyStorage:$STORE").clear().commit()
        prefs("FlutterSecureStorageConfiguration:$STORE").clear()
            .putString("FlutterSecureSAlgorithmKey", "AES_GCM_NoPadding")
            .putString("FlutterSecureSAlgorithmStorage", "AES_GCM_NoPadding")
            .commit()
    }
}

// Clears a copied secret after a delay without reading the clipboard first:
// from the background Android 10+ won't let the app read it, so a
// read-then-clear never cleared anything once you switched apps to paste.
// If something else is copied meanwhile and we can see it, keep it. Kept
// per process (not per Activity), like the engine, so a swipe-away doesn't
// cancel it or leave it tied to a destroyed Activity.
private object SecretClipboard {
    private val handler = Handler(Looper.getMainLooper())
    private var pendingClear: Runnable? = null
    private var listener: ClipboardManager.OnPrimaryClipChangedListener? = null
    private var cm: ClipboardManager? = null

    fun manager(context: Context) =
        context.applicationContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager

    fun cancel() {
        pendingClear?.let { handler.removeCallbacks(it) }
        pendingClear = null
        listener?.let { cm?.removePrimaryClipChangedListener(it) }
        listener = null
    }

    fun clearLater(context: Context, secret: String, delayMs: Long) {
        val m = manager(context)
        cm = m
        val l = ClipboardManager.OnPrimaryClipChangedListener {
            val now = try { m.primaryClip?.getItemAt(0)?.text?.toString() } catch (e: Exception) { null }
            if (now != null && now != secret) cancel()
        }
        listener = l
        m.addPrimaryClipChangedListener(l)
        val clear = Runnable {
            cancel()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                m.clearPrimaryClip()
            } else {
                m.setPrimaryClip(ClipData.newPlainText("", ""))
            }
        }
        pendingClear = clear
        handler.postDelayed(clear, delayMs)
    }
}
