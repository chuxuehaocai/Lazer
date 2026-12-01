package dev.naominet.lazer

import android.Manifest
import android.app.UiModeManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import android.os.VibrationEffect
import android.os.Vibrator
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.os.VibratorManager
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import com.ryanheise.audioservice.AudioService
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlin.math.roundToInt

/// The app's own haptics channel, mirroring the iOS `AppDelegate` handler.
///
/// Flutter's built-in `HapticFeedback` maps taps to `CLOCK_TICK`, which many
/// Android devices do not implement and which ignores the user's intensity
/// setting. Driving the vibrator directly gives every device the same short
/// tick and lets the analytics-free intensity slider control its strength.
class MainActivity : AudioServiceActivity() {
    private var vibrator: Vibrator? = null
    private var permissionResult: MethodChannel.Result? = null
    private var notificationStartResult: MethodChannel.Result? = null
    private var storageResult: MethodChannel.Result? = null
    private var logExportResult: MethodChannel.Result? = null
    private var logExportText: String? = null
    private var statusBarHidden = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        if (!flutterEngine.plugins.has(AndroidUsbAudioPlugin::class.java)) {
            flutterEngine.plugins.add(AndroidUsbAudioPlugin())
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_SERVICE_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "start") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                startAudioServiceWhenAllowed(result)
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.naominet.lazer/logs")
            .setMethodCallHandler { call, result ->
                if (call.method != "export") {
                    result.notImplemented()
                } else if (logExportResult != null) {
                    result.error("busy", "An export is already open", null)
                } else {
                    logExportText = call.argument<String>("text") ?: ""
                    logExportResult = result
                    try {
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "text/plain"
                            putExtra(Intent.EXTRA_TITLE, call.argument<String>("name") ?: "Lazer-log.txt")
                        }
                        startActivityForResult(intent, 4102)
                    } catch (error: Exception) {
                        logExportResult = null
                        logExportText = null
                        result.error("export_failed", error.message, null)
                    }
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, HAPTICS_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "impact") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val intensity = ((call.argument<Number>("intensity") ?: .5).toFloat())
                    .coerceIn(0f, 1f)
                val kind = call.argument<String>("kind") ?: "tap"
                impact(intensity, kind)
                result.success(null)
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, LOCAL_MEDIA_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasAudioAccess" -> result.success(hasAudioAccess())
                    "requestAudioAccess" -> requestAudioAccess(result)
                    "hasAllFilesAccess" -> result.success(hasAllFilesAccess())
                    "requestAllFilesAccess" -> requestAllFilesAccess(result)
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TV_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isTelevision" -> result.success(isTelevision())
                    "watchShape" -> result.success(mapOf(
                        "watch" to isWatch(),
                        "round" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && resources.configuration.isScreenRound)
                    ))
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SYSTEM_UI_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isTablet" -> result.success(
                        resources.configuration.smallestScreenWidthDp >= TABLET_SMALLEST_WIDTH_DP
                    )
                    "setStatusBarHidden" -> {
                        statusBarHidden = call.argument<Boolean>("hidden") == true
                        applyStatusBarVisibility()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, APP_LIFECYCLE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "background" -> {
                        result.success(moveTaskToBack(true))
                    }
                    "exit" -> {
                        // Dart stops the engine first; stop the foreground
                        // service as a second line of defence before removing
                        // the TV activity from recents.
                        stopService(Intent(this, AudioService::class.java))
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                            finishAndRemoveTask()
                        } else {
                            finish()
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATES_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "openUrl" -> {
                        val url = call.argument<String>("url")?.trim()
                        if (url.isNullOrEmpty()) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        result.success(openInBrowser(url))
                    }
                    "installApk" -> {
                        val path = call.argument<String>("path")?.trim()
                        if (path.isNullOrEmpty()) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        result.success(installApk(path))
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SYSTEM_WIDGETS_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "updateRecentPlayback") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val data = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                PlayCountWidgetProvider.publish(applicationContext, data) { error ->
                    runOnUiThread {
                        if (error == null) result.success(null)
                        else result.error("widget_update_failed", error.message, null)
                    }
                }
            }
    }

    private fun startAudioServiceWhenAllowed(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            if (notificationStartResult != null) {
                // The first request owns the permission dialog. The service can
                // still be started for a concurrent playback transition.
                startAudioService(result)
                return
            }
            notificationStartResult = result
            requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_REQUEST,
            )
            return
        }
        startAudioService(result)
    }

    private fun startAudioService(result: MethodChannel.Result) {
        try {
            val intent = Intent(this, AudioService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                // Start from the visible activity so Android 17 grants
                // the media service while-in-use audio capability.
                ContextCompat.startForegroundService(this, intent)
            } else {
                startService(intent)
            }
            result.success(null)
        } catch (error: Exception) {
            result.error("audio_service_start_failed", error.message, null)
        }
    }

    override fun onResume() {
        super.onResume()
        applyStatusBarVisibility()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) applyStatusBarVisibility()
    }

    private fun applyStatusBarVisibility() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val controller = window.insetsController ?: return
            if (statusBarHidden) {
                controller.hide(WindowInsets.Type.statusBars())
            } else {
                controller.show(WindowInsets.Type.statusBars())
            }
            controller.systemBarsBehavior =
                WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            return
        }
        @Suppress("DEPRECATION")
        window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
            View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
            if (statusBarHidden) {
                View.SYSTEM_UI_FLAG_FULLSCREEN or View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
            } else {
                0
            }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == STORAGE_REQUEST) {
            storageResult?.success(hasAllFilesAccess())
            storageResult = null
            return
        }
        if (requestCode != 4102) return
        val pending = logExportResult ?: return
        val text = logExportText ?: ""
        logExportText = null
        if (resultCode != RESULT_OK || data?.data == null) {
            logExportResult = null
            pending.success(false)
            return
        }
        val destination = data.data!!
        Thread({
            try {
                val output = contentResolver.openOutputStream(destination)
                    ?: throw IllegalStateException("Cannot open the selected file")
                output.use { it.write(text.toByteArray(Charsets.UTF_8)) }
                runOnUiThread {
                    logExportResult = null
                    pending.success(true)
                }
            } catch (error: Exception) {
                runOnUiThread {
                    logExportResult = null
                    pending.error("export_failed", error.message, null)
                }
            }
        }, "lazer-log-export").start()
    }

    /// Opens a release page without carrying `url_launcher` just for one link.
    private fun openInBrowser(url: String): Boolean = try {
        val uri = Uri.parse(url)
        if (uri.scheme != "https" && uri.scheme != "http") {
            false
        } else {
            startActivity(
                Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
            true
        }
    } catch (_: Exception) {
        // A device without a browser is unusual but not an error worth crashing
        // for; the update dialog still shows the URL as selectable text.
        false
    }

    /// Hands a downloaded APK to the platform installer.
    ///
    /// The file lives in the app's own cache directory, so it is shared through
    /// the `FileProvider` declared in the manifest rather than a `file://` URI
    /// (which Android 7 removed). Without the "install unknown apps" grant the
    /// system shows its own settings screen instead of the install prompt, so
    /// the result still means the user was given a way forward.
    private fun installApk(path: String): Boolean = try {
        val file = java.io.File(path)
        if (!file.isFile) {
            false
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                !packageManager.canRequestPackageInstalls()
            ) {
                startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:$packageName")
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
            }
            val uri = FileProvider.getUriForFile(this, "$packageName.updates", file)
            startActivity(
                Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, "application/vnd.android.package-archive")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
            true
        }
    } catch (_: Exception) {
        false
    }

    /// Whether this device is a television, so Dart can switch to the ten-foot
    /// layout and make every tap target reachable with a D-pad remote.
    ///
    /// Leanback is the official answer, but cheap set-top boxes often ship
    /// without the feature flag while still having a television UI mode or no
    /// touch screen at all; all three shapes are recognised.
    private fun isTelevision(): Boolean {
        if (isWatch()) return false
        val uiMode =
            (getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager)?.currentModeType
        if (uiMode == Configuration.UI_MODE_TYPE_TELEVISION) return true
        val manager = packageManager
        if (manager.hasSystemFeature(PackageManager.FEATURE_LEANBACK) ||
            manager.hasSystemFeature(PackageManager.FEATURE_TELEVISION) ||
            manager.hasSystemFeature(TELEVISION_FEATURE)
        ) {
            return true
        }
        // No touch input means the only way through the app is a D-pad.
        return !manager.hasSystemFeature(PackageManager.FEATURE_TOUCHSCREEN) &&
            !manager.hasSystemFeature(PackageManager.FEATURE_FAKETOUCH)
    }

    private fun isWatch(): Boolean {
        if (packageManager.hasSystemFeature(PackageManager.FEATURE_WATCH) ||
            ((getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager)?.currentModeType ==
                Configuration.UI_MODE_TYPE_WATCH)) return true
        // Full Android watches often identify as phones. A tiny, nearly square
        // built-in display still needs the compact watch surface. Do not apply
        // this heuristic to a phone's split-screen window.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && isInMultiWindowMode) return false
        val metrics = resources.displayMetrics
        val density = metrics.density.coerceAtLeast(1f)
        val width = metrics.widthPixels / density
        val height = metrics.heightPixels / density
        val shortEdge = minOf(width, height)
        val longEdge = maxOf(width, height)
        return shortEdge > 0f && longEdge <= 320f && shortEdge / longEdge >= .85f
    }

    /// `READ_MEDIA_AUDIO` replaced `READ_EXTERNAL_STORAGE` on Android 13.
    private fun audioPermission(): String =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }

    private fun hasAudioAccess(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && Environment.isExternalStorageManager()) return true
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        return checkSelfPermission(audioPermission()) == PackageManager.PERMISSION_GRANTED
    }

    private fun hasAllFilesAccess(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        } else true

    private fun requestAllFilesAccess(result: MethodChannel.Result) {
        if (hasAllFilesAccess()) {
            result.success(true)
            return
        }
        if (storageResult != null || permissionResult != null) {
            result.success(false)
            return
        }
        storageResult = result
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            requestPermissions(arrayOf(
                Manifest.permission.READ_EXTERNAL_STORAGE,
                Manifest.permission.WRITE_EXTERNAL_STORAGE
            ), STORAGE_REQUEST)
            return
        }
        try {
            try {
                startActivityForResult(Intent(
                    Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                    Uri.parse("package:$packageName")
                ), STORAGE_REQUEST)
            } catch (_: android.content.ActivityNotFoundException) {
                startActivityForResult(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION), STORAGE_REQUEST)
            }
        } catch (error: Exception) {
            storageResult = null
            result.error("storage_settings_failed", error.message, null)
        }
    }

    private fun requestAudioAccess(result: MethodChannel.Result) {
        if (hasAudioAccess()) {
            result.success(true)
            return
        }
        // A permission dialog is already on screen; never stack two requests.
        if (permissionResult != null || storageResult != null) {
            result.success(false)
            return
        }
        permissionResult = result
        requestPermissions(arrayOf(audioPermission()), PERMISSION_REQUEST)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == NOTIFICATION_REQUEST) {
            val pending = notificationStartResult
            notificationStartResult = null
            if (pending != null) startAudioService(pending)
            return
        }
        if (requestCode == STORAGE_REQUEST) {
            storageResult?.success(hasAllFilesAccess())
            storageResult = null
            return
        }
        if (requestCode != PERMISSION_REQUEST) return
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        permissionResult?.success(granted)
        permissionResult = null
    }

    private fun impact(intensity: Float, kind: String) {
        val vibrator = vibrator ?: resolveVibrator().also { vibrator = it } ?: return
        if (!vibrator.hasVibrator()) return
        val milliseconds = when (kind) {
            "boundary" -> 26L
            "detent" -> 8L
            else -> 12L
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            // Amplitude 1..255: 0 is not a valid one-shot amplitude, and a
            // non-zero floor keeps the faintest setting perceptible.
            val amplitude = (intensity * 255f).roundToInt().coerceIn(1, 255)
            vibrator.vibrate(VibrationEffect.createOneShot(milliseconds, amplitude))
        } else {
            @Suppress("DEPRECATION")
            vibrator.vibrate(milliseconds)
        }
    }

    private fun resolveVibrator(): Vibrator? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        (getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)?.defaultVibrator
    } else {
        @Suppress("DEPRECATION")
        getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
    }

    private companion object {
        const val AUDIO_SERVICE_CHANNEL = "dev.naominet.lazer/audio_service"
        const val HAPTICS_CHANNEL = "dev.naominet.lazer/haptics"
        const val LOCAL_MEDIA_CHANNEL = "dev.naominet.lazer/local_media"
        const val TV_CHANNEL = "dev.naominet.lazer/tv"
        const val APP_LIFECYCLE_CHANNEL = "dev.naominet.lazer/app_lifecycle"
        const val UPDATES_CHANNEL = "dev.naominet.lazer/updates"
        const val SYSTEM_WIDGETS_CHANNEL = "dev.naominet.lazer/system_widgets"
        const val SYSTEM_UI_CHANNEL = "dev.naominet.lazer/system_ui"
        const val TELEVISION_FEATURE = "android.hardware.type.television"
        const val TABLET_SMALLEST_WIDTH_DP = 600
        const val NOTIFICATION_REQUEST = 4100
        const val PERMISSION_REQUEST = 4101
        const val STORAGE_REQUEST = 4103
    }
}
