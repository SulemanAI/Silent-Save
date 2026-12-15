package com.silentsave.silentsave

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.DocumentsContract
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.util.Log
import androidx.core.content.ContextCompat

import androidx.work.*
import com.silentsave.silentsave.callrecorder.CallRecorderAccessibilityService
import com.silentsave.silentsave.stealth.StealthCaptureTileService
import com.silentsave.silentsave.stealth.StealthShortcutManager
import com.silentsave.silentsave.stealth.StealthTriggerDispatcher
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import java.util.concurrent.TimeUnit

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val TAG = "SilentSaveMain"
        private const val CHANNEL = "com.silentsave/notifications"
        private const val PREFS_NAME = "notification_data"
        private const val SAF_REQUEST_CODE = 2001

        @Volatile
        private var activeMethodChannel: MethodChannel? = null

        @Volatile
        var isActivityResumed: Boolean = false

        private val mainLooperHandler = android.os.Handler(android.os.Looper.getMainLooper())
        private var pendingNotifyRunnable: Runnable? = null
        private val notifyLock = Any()

        /**
         * Notify Flutter UI that new messages or media attachments have been linked
         * natively into SQLite so the UI updates immediately without manual reload.
         * DEBOUNCED: Coalesces burst notifications (e.g. 50 in 3 seconds) into a
         * single UI refresh event every 500ms, completely eliminating MethodChannel flooding
         * and UI thread lockups.
         *
         * Works seamlessly across the `:bg` and main processes via package-scoped broadcast.
         */
        fun notifyFlutterMessageOrMediaUpdated(context: Context? = null) {
            synchronized(notifyLock) {
                if (pendingNotifyRunnable != null) {
                    return // Already scheduled to fire within debounce window
                }
                val appCtx = context?.applicationContext
                val runnable = Runnable {
                    synchronized(notifyLock) {
                        pendingNotifyRunnable = null
                    }
                    if (activeMethodChannel != null && isActivityResumed) {
                        try {
                            activeMethodChannel?.invokeMethod(
                                "onNotificationReceived",
                                mapOf("event" to "db_updated")
                            )
                        } catch (_: Exception) {}
                    }
                    if (appCtx != null) {
                        try {
                            val intent = Intent(BackgroundBridge.ACTION_DB_UPDATED).apply {
                                setPackage(appCtx.packageName)
                                putExtra(BackgroundBridge.EXTRA_SENDER_PID, android.os.Process.myPid())
                            }
                            appCtx.sendBroadcast(intent)
                        } catch (_: Exception) {}
                    }
                }
                pendingNotifyRunnable = runnable
                mainLooperHandler.postDelayed(runnable, 500L)
            }
        }

        private const val ALERT_CHANNEL_ID = "silentsave_keyword_alerts"

        /**
         * Displays a high-priority local notification when an incoming message
         * matches a user-defined keyword or contact alert rule.
         */
        fun showKeywordAlertNotification(
            context: Context,
            rulePattern: String,
            matchType: String,
            sender: String,
            senderName: String,
            message: String,
            app: String
        ) {
            try {
                if (Build.VERSION.SDK_INT >= 33 &&
                    androidx.core.content.ContextCompat.checkSelfPermission(
                        context,
                        android.Manifest.permission.POST_NOTIFICATIONS
                    ) != PackageManager.PERMISSION_GRANTED
                ) {
                    return
                }

                val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    val channel = android.app.NotificationChannel(
                        ALERT_CHANNEL_ID,
                        "Keyword & Contact Alerts",
                        android.app.NotificationManager.IMPORTANCE_HIGH
                    ).apply {
                        description = "Notifies when watched keywords or contacts appear in messages"
                    }
                    manager.createNotificationChannel(channel)
                }

                val launchIntent = context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
                }
                val contentIntent = if (launchIntent != null) {
                    android.app.PendingIntent.getActivity(
                        context,
                        1042,
                        launchIntent,
                        android.app.PendingIntent.FLAG_UPDATE_CURRENT or android.app.PendingIntent.FLAG_IMMUTABLE
                    )
                } else null

                val who = if (senderName.isNotBlank() && senderName != sender) "$senderName ($sender)" else sender
                val appLabel = when {
                    app.contains("whatsapp", ignoreCase = true) -> "WhatsApp"
                    app.contains("instagram", ignoreCase = true) -> "Instagram"
                    else -> "SilentSave"
                }
                val title = if (matchType == "contact") {
                    "Contact Alert: $who ($appLabel)"
                } else {
                    "Keyword Alert \"$rulePattern\" • $appLabel"
                }
                val body = "$who: $message"

                val notif = androidx.core.app.NotificationCompat.Builder(context, ALERT_CHANNEL_ID)
                    .setSmallIcon(R.mipmap.ic_launcher)
                    .setContentTitle(title)
                    .setContentText(body)
                    .setStyle(androidx.core.app.NotificationCompat.BigTextStyle().bigText(body))
                    .setPriority(androidx.core.app.NotificationCompat.PRIORITY_HIGH)
                    .setAutoCancel(true)
                    .apply { if (contentIntent != null) setContentIntent(contentIntent) }
                    .build()

                val notifId = ((System.currentTimeMillis() and 0x7FFFFFFFL).toInt()).coerceAtLeast(10000)
                manager.notify(notifId, notif)
            } catch (e: Exception) {
                Log.w(TAG, "showKeywordAlertNotification error: ${e.message}")
            }
        }
    }

    // Holds the pending Flutter result for the SAF permission request.
    // Set before launching ACTION_OPEN_DOCUMENT_TREE, resolved in onActivityResult.
    private var pendingSafResult: MethodChannel.Result? = null

    // Platform channel bridge for the Call Recorder module (isolated from notification capture)
    private var callRecorderChannelHandler: com.silentsave.silentsave.callrecorder.CallRecorderChannelHandler? = null

    private var dbUpdateReceiver: BroadcastReceiver? = null

    override fun onResume() {
        super.onResume()
        isActivityResumed = true
    }

    override fun onPause() {
        isActivityResumed = false
        super.onPause()
    }

    private fun registerDbUpdateReceiver() {
        unregisterDbUpdateReceiver()
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action != BackgroundBridge.ACTION_DB_UPDATED) return
                val senderPid = intent.getIntExtra(BackgroundBridge.EXTRA_SENDER_PID, -1)
                if (senderPid == android.os.Process.myPid()) return
                if (!isActivityResumed) return
                try {
                    activeMethodChannel?.invokeMethod(
                        "onNotificationReceived",
                        mapOf("event" to "db_updated")
                    )
                } catch (_: Exception) {}
            }
        }
        ContextCompat.registerReceiver(
            this,
            receiver,
            IntentFilter(BackgroundBridge.ACTION_DB_UPDATED),
            ContextCompat.RECEIVER_NOT_EXPORTED
        )
        dbUpdateReceiver = receiver
    }

    private fun unregisterDbUpdateReceiver() {
        dbUpdateReceiver?.let {
            try {
                unregisterReceiver(it)
            } catch (_: Exception) {}
        }
        dbUpdateReceiver = null
    }

    fun forceRebindNls(context: Context) {
        try {
            val componentName = ComponentName(context, NotificationListener::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                NotificationListenerService.requestRebind(componentName)
            }
            Log.i(TAG, "forceRebindNls: safe requestRebind requested (system token preserved)")
        } catch (e: Exception) {
            Log.e(TAG, "forceRebindNls error: ${e.message}")
        }
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        Log.i(TAG, "onTrimMemory level: $level")
        if (level >= TRIM_MEMORY_BACKGROUND || level >= TRIM_MEMORY_UI_HIDDEN) {
            activeMethodChannel?.invokeMethod("onTrimMemory", mapOf("level" to level))
            System.gc()
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        activeMethodChannel = channel

        // Register Call Recorder MethodChannel + EventChannel
        callRecorderChannelHandler?.dispose()
        callRecorderChannelHandler = com.silentsave.silentsave.callrecorder.CallRecorderChannelHandler(this).also {
            it.register(flutterEngine)
        }

        registerDbUpdateReceiver()

        // Publish launcher long-press stealth capture shortcuts
        StealthShortcutManager.publishDynamicShortcuts(applicationContext)

        Log.d(TAG, "Configuring Flutter engine")

        // Start the foreground KeepAliveService to prevent OEM battery kill
        try {
            KeepAliveService.start(applicationContext)
            Log.i(TAG, "KeepAliveService started from MainActivity")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to start KeepAliveService: ${e.message}")
        }

        // Schedule NLS health check worker to keep NLS alive on aggressive OEM phones
        NlsHealthWorker.schedule(applicationContext)

        // Recover from OEM force-stop / One-key clean:
        // If permission is enabled but NLS is disconnected, toggle component state to re-trigger binding
        if (isNotificationServiceEnabled() && !BackgroundBridge.isNlsConnected(applicationContext)) {
            Log.i(TAG, "NLS disconnected with permission granted -> executing forceRebindNls on startup")
            forceRebindNls(applicationContext)
        }
        
        channel.setMethodCallHandler { call, result ->
            Log.d(TAG, "Method call: ${call.method}")
            when (call.method) {
                "forceRebindNls" -> {
                    forceRebindNls(applicationContext)
                    result.success(true)
                }
                "isNotificationPermissionGranted" -> {
                    val granted = isNotificationServiceEnabled()
                    Log.d(TAG, "Permission: $granted")
                    result.success(granted)
                }
                "isNlsConnected" -> {
                    val connected = BackgroundBridge.isNlsConnected(applicationContext)
                    if (!connected && isNotificationServiceEnabled()) {
                        forceRebindNls(applicationContext)
                    }
                    result.success(connected)
                }
                "openNotificationSettings" -> {
                    openNotificationSettings()
                    result.success(null)
                }
                "scheduleCleanupJob" -> {
                    scheduleCleanupJob()
                    result.success(null)
                }
                "getPendingNotifications" -> {
                    val data = getPendingNotifications()
                    Log.d(TAG, "Returning ${data.size} notifications")
                    result.success(data)
                }
                "checkCleanupRequested" -> {
                    result.success(checkAndClearCleanupFlag())
                }
                "isBatteryOptimizationExempt" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                        result.success(pm.isIgnoringBatteryOptimizations(packageName))
                    } else {
                        result.success(true)
                    }
                }
                "requestBatteryOptimizationExemption" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                        if (!pm.isIgnoringBatteryOptimizations(packageName)) {
                            startActivity(Intent(
                                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                                Uri.parse("package:$packageName")
                            ))
                        }
                    }
                    result.success(null)
                }
                "getManufacturer" -> {
                    result.success(android.os.Build.MANUFACTURER)
                }
                "openOemBatterySettings" -> {
                    val pkg = call.argument<String>("package")
                    if (pkg != null) {
                        try {
                            val intent = Intent(Intent.ACTION_MAIN)
                            intent.setPackage(pkg)
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                        } catch (e: Exception) {
                            Log.w(TAG, "OEM battery settings not found for package: $pkg")
                        }
                    }
                    result.success(null)
                }
                "requestNlsRebind" -> {
                    try {
                        val componentName = ComponentName(this, NotificationListener::class.java)
                        android.service.notification.NotificationListenerService.requestRebind(componentName)
                        Log.i(TAG, "Manual NLS rebind requested")
                        result.success(true)
                    } catch (e: Exception) {
                        Log.e(TAG, "Failed to request rebind: ${e.message}")
                        result.success(false)
                    }
                }

                // ── SAF permission for WhatsApp media folder ────────────────────────
                "requestWhatsAppSafPermission" -> {
                    pendingSafResult = result
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                        addFlags(
                            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                        )
                        // Hint the picker to the WhatsApp media folder.
                        // ⚠️ ANDROID 11+ NOTE: ACTION_OPEN_DOCUMENT_TREE cannot start
                        // AT Android/data/ or Android/media/ root on some ROMs —
                        // the user must navigate there manually. The hint is best-effort.
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            val hint = buildSafInitialUri()
                            if (hint != null) putExtra(DocumentsContract.EXTRA_INITIAL_URI, hint)
                        }
                    }
                    try {
                        startActivityForResult(intent, SAF_REQUEST_CODE)
                    } catch (e: Exception) {
                        Log.e(TAG, "Failed to launch SAF picker: ${e.message}")
                        pendingSafResult = null
                        result.success(false)
                    }
                }

                "getSafPermissionStatus" -> {
                    result.success(BackgroundBridge.hasSafPermission(applicationContext))
                }

                // ── Media queue: read and clear media_queue.json ────────────────────
                "getMediaQueue" -> {
                    val data = getMediaQueue()
                    Log.d(TAG, "Returning ${data.size} media queue entries")
                    result.success(data)
                }

                // ── Open external URL in default browser ─────────────────────────────
                "openUrl" -> {
                    val url = call.argument<String>("url")?.trim()
                    if (url != null &&
                        (url.startsWith("http://", ignoreCase = true) ||
                            url.startsWith("https://", ignoreCase = true))) {
                        try {
                            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            Log.w(TAG, "openUrl error: ${e.message}")
                            result.success(false)
                        }
                    } else {
                        result.error("INVALID_ARGS", "Invalid or missing URL", null)
                    }
                }

                // ── Open document/file via FileProvider in default viewer app ────────
                "openFile" -> {
                    val filePath = call.argument<String>("filePath")
                    if (filePath != null) {
                        try {
                            val file = File(filePath)
                            if (file.exists()) {
                                val uri = androidx.core.content.FileProvider.getUriForFile(
                                    applicationContext,
                                    "${applicationContext.packageName}.fileprovider",
                                    file
                                )
                                val ext = file.extension.lowercase(java.util.Locale.US)
                                val mime = android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
                                    ?: when (ext) {
                                        "pdf" -> "application/pdf"
                                        "doc" -> "application/msword"
                                        "docx" -> "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
                                        "csv" -> "text/csv"
                                        "xls" -> "application/vnd.ms-excel"
                                        "xlsx" -> "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
                                        "txt" -> "text/plain"
                                        "ppt" -> "application/vnd.ms-powerpoint"
                                        "pptx" -> "application/vnd.openxmlformats-officedocument.presentationml.presentation"
                                        "zip" -> "application/zip"
                                        else -> "*/*"
                                    }
                                val intent = Intent(Intent.ACTION_VIEW).apply {
                                    setDataAndType(uri, mime)
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                val chooser = Intent.createChooser(intent, "Open with...").apply {
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(chooser)
                                result.success(true)
                            } else {
                                result.error("FILE_NOT_FOUND", "File not found: $filePath", null)
                            }
                        } catch (e: Exception) {
                            Log.e(TAG, "openFile error: ${e.message}")
                            result.error("OPEN_FAILED", e.message, null)
                        }
                    } else {
                        result.error("INVALID_ARGS", "filePath is null", null)
                    }
                }

                // ── Copy media (image, audio, video, document) to clipboard ─────────
                "copyMediaToClipboard" -> {
                    val filePath = call.argument<String>("filePath")
                    val filePaths = call.argument<List<String>>("filePaths")
                    val text = call.argument<String>("text")

                    val paths = when {
                        !filePaths.isNullOrEmpty() -> filePaths
                        !filePath.isNullOrEmpty() -> listOf(filePath)
                        else -> emptyList()
                    }

                    if (paths.isNotEmpty()) {
                        val success = copyMediaToClipboard(paths, text)
                        result.success(success)
                    } else {
                        result.error("INVALID_ARGS", "No file paths provided", null)
                    }
                }

                // ── Silent Capture methods ──────────────────────────────────────────
                "capturePhoto" -> {
                    val useFront = call.argument<Boolean>("useFrontCamera") ?: false
                    SilentCaptureService.capturePhoto(applicationContext, useFront)
                    result.success(true)
                }
                "startVideoRecording" -> {
                    val useFront = call.argument<Boolean>("useFrontCamera") ?: false
                    val duration = call.argument<Int>("durationSec") ?: 0
                    val quality = call.argument<String>("quality") ?: "720p"
                    SilentCaptureService.startVideo(applicationContext, useFront, duration, quality)
                    result.success(true)
                }
                "stopVideoRecording" -> {
                    SilentCaptureService.stopVideo(applicationContext)
                    result.success(true)
                }
                "startAudioRecording" -> {
                    val duration = call.argument<Int>("durationSec") ?: 0
                    SilentCaptureService.startAudio(applicationContext, duration)
                    result.success(true)
                }
                "stopAudioRecording" -> {
                    SilentCaptureService.stopAudio(applicationContext)
                    result.success(true)
                }
                "getCapturedMedia" -> {
                    val media = SilentCaptureService.listCapturedMedia(applicationContext)
                    result.success(media)
                }
                "deleteCapturedMedia" -> {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        val file = java.io.File(path)
                        val trashDir = SilentCaptureService.getTrashDir(applicationContext)
                        val trashFile = java.io.File(trashDir, file.name)
                        
                        val moved = file.exists() && file.renameTo(trashFile)
                        if (moved) {
                            // Reset the last modified timestamp to NOW so the 24h countdown starts
                            trashFile.setLastModified(System.currentTimeMillis())
                        }
                        result.success(moved)
                    } else {
                        result.success(false)
                    }
                }
                "getTrashedMedia" -> {
                    val media = SilentCaptureService.listTrashedMedia(applicationContext)
                    result.success(media)
                }
                "restoreTrashedMedia" -> {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        val file = java.io.File(path)
                        val captureDir = SilentCaptureService.getCaptureDir(applicationContext)
                        val captureFile = java.io.File(captureDir, file.name)
                        
                        val restored = file.exists() && file.renameTo(captureFile)
                        result.success(restored)
                    } else {
                        result.success(false)
                    }
                }
                "permanentDeleteMedia" -> {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        val file = java.io.File(path)
                        val deleted = file.exists() && file.delete()
                        result.success(deleted)
                    } else {
                        result.success(false)
                    }
                }
                "emptyTrash" -> {
                    val trashDir = SilentCaptureService.getTrashDir(applicationContext)
                    var allDeleted = true
                    trashDir.listFiles()?.forEach {
                        if (!it.delete()) allDeleted = false
                    }
                    result.success(allDeleted)
                }
                "getCaptureStatus" -> {
                    result.success(BackgroundBridge.getCaptureStatus(applicationContext))
                }
                "hasCameraPermission" -> {
                    val granted = androidx.core.content.ContextCompat.checkSelfPermission(
                        this, android.Manifest.permission.CAMERA
                    ) == android.content.pm.PackageManager.PERMISSION_GRANTED
                    result.success(granted)
                }
                "hasAudioPermission" -> {
                    val granted = androidx.core.content.ContextCompat.checkSelfPermission(
                        this, android.Manifest.permission.RECORD_AUDIO
                    ) == android.content.pm.PackageManager.PERMISSION_GRANTED
                    result.success(granted)
                }
                "requestAddQuickSettingsTile" -> {
                    StealthShortcutManager.requestAddQuickSettingsTile(this) { status ->
                        runOnUiThread {
                            result.success(status)
                        }
                    }
                }
                "refreshQuickSettingsTile" -> {
                    StealthCaptureTileService.requestRefresh(applicationContext)
                    result.success(true)
                }
                "isPinShortcutSupported" -> {
                    result.success(StealthShortcutManager.isPinShortcutSupported(applicationContext))
                }
                "pinStealthShortcut" -> {
                    val mode = call.argument<String>("mode") ?: StealthTriggerDispatcher.MODE_PHOTO
                    val label = call.argument<String>("label")
                    val ok = StealthShortcutManager.pinShortcut(applicationContext, mode, label)
                    result.success(ok)
                }
                "getStealthTriggerCapabilities" -> {
                    result.success(mapOf(
                        "supportsOneTapTileAdd" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU),
                        "supportsPinShortcut" to StealthShortcutManager.isPinShortcutSupported(applicationContext),
                        "accessibilityEnabled" to CallRecorderAccessibilityService.isEnabled(applicationContext)
                    ))
                }
                "triggerStealthTest" -> {
                    val mode = call.argument<String>("mode") ?: StealthTriggerDispatcher.MODE_PHOTO
                    val ok = BackgroundBridge.triggerStealthTest(applicationContext, mode)
                    result.success(ok)
                }
                "canGhostReply" -> {
                    val app = call.argument<String>("app") ?: ""
                    val sender = call.argument<String>("sender") ?: ""
                    result.success(BackgroundBridge.canGhostReply(applicationContext, app, sender))
                }
                "sendGhostReply" -> {
                    val app = call.argument<String>("app") ?: ""
                    val sender = call.argument<String>("sender") ?: ""
                    val message = call.argument<String>("message") ?: ""
                    result.success(BackgroundBridge.sendGhostReply(applicationContext, app, sender, message))
                }
                "drainNativeKeywordAlertHits" -> {
                    result.success(BackgroundBridge.drainKeywordAlertHits(applicationContext))
                }
                "showKeywordAlertNotification" -> {
                    showKeywordAlertNotification(
                        context = applicationContext,
                        rulePattern = call.argument<String>("rulePattern") ?: "",
                        matchType = call.argument<String>("matchType") ?: "both",
                        sender = call.argument<String>("sender") ?: "",
                        senderName = call.argument<String>("senderName") ?: "",
                        message = call.argument<String>("message") ?: "",
                        app = call.argument<String>("app") ?: ""
                    )
                    result.success(true)
                }

                else -> { result.notImplemented() }
            }
        }
    }

    /**
     * Copies one or more media files to the Android system clipboard with proper MIME types
     * and FileProvider content URIs, enabling direct pasting in apps (WhatsApp, Telegram, Notes, etc.).
     */
    private fun copyMediaToClipboard(paths: List<String>, text: String?): Boolean {
        return try {
            val validFiles = paths.map { File(it) }.filter { it.exists() }
            if (validFiles.isEmpty()) return false

            val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            val items = mutableListOf<ClipData.Item>()
            val mimeTypes = mutableSetOf<String>()

            val commonPackages = listOf(
                "com.whatsapp",
                "com.whatsapp.w4b",
                "org.telegram.messenger",
                "com.google.android.talk",
                "com.google.android.apps.messaging",
                "com.facebook.orca",
                "com.instagram.android",
                "com.google.android.inputmethod.latin",
                "com.samsung.android.honeyboard"
            )

            for ((index, file) in validFiles.withIndex()) {
                val uri = androidx.core.content.FileProvider.getUriForFile(
                    applicationContext,
                    "${applicationContext.packageName}.fileprovider",
                    file
                )

                // Proactively grant temporary read permission to common messaging apps and keyboards
                for (pkg in commonPackages) {
                    try {
                        grantUriPermission(pkg, uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    } catch (_: Exception) {}
                }

                val ext = file.extension.lowercase(java.util.Locale.US)
                val mime = android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
                    ?: when (ext) {
                        "jpg", "jpeg" -> "image/jpeg"
                        "png" -> "image/png"
                        "webp" -> "image/webp"
                        "gif" -> "image/gif"
                        "mp4" -> "video/mp4"
                        "opus" -> "audio/opus"
                        "ogg" -> "audio/ogg"
                        "mp3" -> "audio/mpeg"
                        "m4a" -> "audio/mp4"
                        "pdf" -> "application/pdf"
                        "doc" -> "application/msword"
                        "docx" -> "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
                        "csv" -> "text/csv"
                        "xls" -> "application/vnd.ms-excel"
                        "xlsx" -> "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
                        "txt" -> "text/plain"
                        "zip" -> "application/zip"
                        else -> "*/*"
                    }
                mimeTypes.add(mime)

                if (index == 0 && !text.isNullOrBlank()) {
                    items.add(ClipData.Item(text, null, null, uri))
                } else {
                    items.add(ClipData.Item(uri))
                }
            }

            if (!text.isNullOrBlank()) {
                mimeTypes.add(ClipDescription.MIMETYPE_TEXT_PLAIN)
            }
            mimeTypes.add(ClipDescription.MIMETYPE_TEXT_URILIST)

            val clipData = ClipData(
                ClipDescription(validFiles.first().name, mimeTypes.toTypedArray()),
                items[0]
            )
            for (i in 1 until items.size) {
                clipData.addItem(items[i])
            }

            clipboard.setPrimaryClip(clipData)
            Log.i(TAG, "Successfully copied ${validFiles.size} media file(s) to clipboard")
            true
        } catch (e: Exception) {
            Log.e(TAG, "copyMediaToClipboard error: ${e.message}", e)
            false
        }
    }

    private fun isNotificationServiceEnabled(): Boolean {
        val flat = Settings.Secure.getString(
            contentResolver,
            "enabled_notification_listeners"
        ) ?: return false

        val serviceComponent = ComponentName(this, NotificationListener::class.java)
        return flat.contains(serviceComponent.flattenToString())
    }



    private fun openNotificationSettings() {
        startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
    }

    private fun scheduleCleanupJob() {
        val constraints = Constraints.Builder()
            .setRequiresBatteryNotLow(true)
            .build()

        val cleanupRequest = PeriodicWorkRequestBuilder<CleanupWorker>(
            1, TimeUnit.DAYS
        )
            .setConstraints(constraints)
            .setInitialDelay(1, TimeUnit.HOURS)
            .build()

        WorkManager.getInstance(applicationContext).enqueueUniquePeriodicWork(
            "cleanup_old_messages",
            ExistingPeriodicWorkPolicy.KEEP,
            cleanupRequest
        )
    }

    private fun getNotificationsFile(): File {
        return NotificationListener.getNotificationsFilePath(applicationContext)
    }

    /**
     * Read and atomically clear pending notifications.
     * 
     * Safety guarantees:
     * 1. File locking prevents concurrent writes from NotificationListener
     * 2. We only clear the file AFTER successfully parsing all entries
     * 3. If clearing fails, data stays on disk and will be re-read next poll
     * 4. Individual corrupt entries are skipped, not fatal
     */
    private fun getPendingNotifications(): List<Map<String, Any?>> {
        val file = getNotificationsFile()
        val list = mutableListOf<Map<String, Any?>>()
        
        if (!file.exists()) return list
        
        // Quick check: skip if file is empty or just "[]"
        try {
            val size = file.length()
            if (size <= 2) return list  // Empty file or "[]"
        } catch (e: Exception) {
            // Proceed with normal read
        }
        
        try {
            val lockFile = File(file.absolutePath + ".lock")
            lockFile.createNewFile()
            
            RandomAccessFile(lockFile, "rw").use { raf ->
                raf.channel.lock().use { _ ->
                    val jsonString = if (file.exists()) file.readText().trim() else "[]"
                    if (jsonString.isEmpty() || jsonString == "[]") return list
                    
                    val jsonArray = JSONArray(jsonString)
                    if (jsonArray.length() == 0) return list
                    
                    Log.d(TAG, "Reading ${jsonArray.length()} pending notifications")
                    
                    for (i in 0 until jsonArray.length()) {
                        try {
                            val obj = jsonArray.getJSONObject(i)
                            list.add(mapOf(
                                "method" to obj.optString("method", ""),
                                "title" to obj.optString("title", ""),
                                "text" to obj.optString("text", ""),
                                "packageName" to obj.optString("packageName", ""),
                                "timestamp" to obj.optLong("timestamp", 0L),
                                "senderName" to obj.optString("senderName", obj.optString("title", "")),
                                "isGroupChat" to obj.optBoolean("isGroupChat", false),
                                "avatarPath" to obj.optString("avatarPath", ""),
                                "mediaPath" to obj.optString("mediaPath", "")
                            ))
                        } catch (e: Exception) {
                            Log.e(TAG, "Skipping corrupt entry $i: ${e.message}")
                        }
                    }
                    
                    // Only clear AFTER successful parse — prevents data loss
                    // Use atomic write: write tmp then rename
                    try {
                        val tmpFile = File(file.absolutePath + ".tmp")
                        tmpFile.writeText("[]")
                        if (!tmpFile.renameTo(file)) {
                            file.delete()
                            if (!tmpFile.renameTo(file)) {
                                file.writeText("[]")
                                tmpFile.delete()
                            }
                        }
                    } catch (clearErr: Exception) {
                        Log.e(TAG, "Error clearing file (data safe, may re-read): ${clearErr.message}")
                        // Don't rethrow — we already got the data
                    }
                }
            }
        } catch (e: Exception) {
            Log.e(TAG, "Error reading notifications: ${e.message}")
            
            // Fallback without locking
            try {
                val jsonString = file.readText().trim()
                if (jsonString.isNotEmpty() && jsonString != "[]") {
                    val jsonArray = JSONArray(jsonString)
                    for (i in 0 until jsonArray.length()) {
                        try {
                            val obj = jsonArray.getJSONObject(i)
                            list.add(mapOf(
                                "method" to obj.optString("method", ""),
                                "title" to obj.optString("title", ""),
                                "text" to obj.optString("text", ""),
                                "packageName" to obj.optString("packageName", ""),
                                "timestamp" to obj.optLong("timestamp", 0L),
                                "senderName" to obj.optString("senderName", obj.optString("title", "")),
                                "isGroupChat" to obj.optBoolean("isGroupChat", false),
                                "avatarPath" to obj.optString("avatarPath", ""),
                                "mediaPath" to obj.optString("mediaPath", "")
                            ))
                        } catch (_: Exception) {}
                    }
                    file.writeText("[]")
                }
            } catch (fallbackE: Exception) {
                Log.e(TAG, "Fallback failed: ${fallbackE.message}")
                try { file.writeText("[]") } catch (_: Exception) {}
            }
        }
        
        return list
    }

    private fun checkAndClearCleanupFlag(): Boolean {
        val prefs = applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val requested = prefs.getBoolean("cleanup_requested", false)
        if (requested) {
            prefs.edit().putBoolean("cleanup_requested", false).apply()
        }
        return requested
    }

    // ──────────────────────────────────────────────────────────────────────
    // SAF PERMISSION RESULT
    // ──────────────────────────────────────────────────────────────────────

    @Deprecated("Required by FlutterActivity — ActivityResultContracts requires pre-registration")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == SAF_REQUEST_CODE) {
            val uri = data?.data
            if (resultCode == Activity.RESULT_OK && uri != null) {
                Log.i(TAG, "SAF grant received: $uri")
                try {
                    contentResolver.takePersistableUriPermission(
                        uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION
                    )
                } catch (e: Exception) {
                    Log.w(TAG, "takePersistableUriPermission warning: ${e.message}")
                }
                BackgroundBridge.setSafUri(applicationContext, uri.toString())
                pendingSafResult?.success(true)
            } else {
                Log.w(TAG, "SAF picker cancelled or no URI (resultCode=$resultCode)")
                pendingSafResult?.success(false)
            }
            pendingSafResult = null
            return
        }
        if (callRecorderChannelHandler?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    /**
     * Build a URI hint for ACTION_OPEN_DOCUMENT_TREE pointing to WhatsApp's
     * media folder. Android 11+ moved it to Android/media/com.whatsapp/.
     * This is a best-effort hint; the user can navigate elsewhere in the picker.
     */
    private fun buildSafInitialUri(): Uri? {
        return try {
            // Try Android 11+ scoped path first
            val path11 = "primary:Android/media/com.whatsapp/WhatsApp/Media"
            DocumentsContract.buildDocumentUri(
                "com.android.externalstorage.documents",
                path11
            )
        } catch (_: Exception) {
            try {
                // Fallback: legacy WhatsApp path (Android < 11)
                val pathLegacy = "primary:WhatsApp/Media"
                DocumentsContract.buildDocumentUri(
                    "com.android.externalstorage.documents",
                    pathLegacy
                )
            } catch (_: Exception) { null }
        }
    }

    // ──────────────────────────────────────────────────────────────────────
    // MEDIA QUEUE READER
    // ──────────────────────────────────────────────────────────────────────

    /**
     * Read and atomically clear media_queue.json.
     * Same safety guarantees as getPendingNotifications():
     *  1. File locking prevents concurrent writes from MediaWatcherService
     *  2. File cleared only AFTER successful parse
     *  3. Individual corrupt entries are skipped
     */
    private fun getMediaQueue(): List<Map<String, Any?>> {
        val file = MediaWatcherService.getMediaQueueFile(applicationContext)
        val list = mutableListOf<Map<String, Any?>>()
        if (!file.exists() || file.length() <= 2) return list

        try {
            val lockFile = File(file.absolutePath + ".lock")
            lockFile.createNewFile()
            RandomAccessFile(lockFile, "rw").use { raf ->
                val lock = try {
                    raf.channel.tryLock() ?: raf.channel.lock()
                } catch (_: java.nio.channels.OverlappingFileLockException) {
                    null
                } catch (_: Exception) {
                    null
                }

                try {
                    val json = if (file.exists()) file.readText().trim() else "[]"
                    if (json.isEmpty() || json == "[]") return list
                    val arr = JSONArray(json)
                    for (i in 0 until arr.length()) {
                        try {
                            val obj = arr.getJSONObject(i)
                            val entry = mutableMapOf<String, Any?>(
                                "originalUri"     to obj.optString("originalUri", ""),
                                "mediaType"       to obj.optString("mediaType", "unknown"),
                                "fileTimestampMs" to obj.optLong("fileTimestampMs", 0L),
                                "sizeBytes"       to obj.optLong("sizeBytes", 0L),
                                "displayName"     to obj.optString("displayName", "")
                            )
                            if (obj.has("filePath")) entry["filePath"] = obj.optString("filePath")
                            if (obj.has("targetSender")) entry["targetSender"] = obj.optString("targetSender")
                            list.add(entry)
                        } catch (e: Exception) {
                            Log.e(TAG, "Corrupt media queue entry $i: ${e.message}")
                        }
                    }
                    // Clear after successful parse
                    try {
                        val tmp = File(file.absolutePath + ".tmp")
                        tmp.writeText("[]")
                        if (!tmp.renameTo(file)) { file.delete(); if (!tmp.renameTo(file)) { file.writeText("[]"); tmp.delete() } }
                    } catch (e: Exception) {
                        Log.e(TAG, "Error clearing media queue (data safe): ${e.message}")
                    }
                } finally {
                    try { lock?.release() } catch (_: Exception) {}
                }
            }
        } catch (e: Exception) {
            Log.e(TAG, "getMediaQueue error: ${e.message}")
            // Fallback without locking
            try {
                val json = file.readText().trim()
                if (json.isNotEmpty() && json != "[]") {
                    val arr = JSONArray(json)
                    for (i in 0 until arr.length()) {
                        try {
                            val obj = arr.getJSONObject(i)
                            val entry = mutableMapOf<String, Any?>(
                                "originalUri"     to obj.optString("originalUri", ""),
                                "mediaType"       to obj.optString("mediaType", "unknown"),
                                "fileTimestampMs" to obj.optLong("fileTimestampMs", 0L),
                                "sizeBytes"       to obj.optLong("sizeBytes", 0L),
                                "displayName"     to obj.optString("displayName", "")
                            )
                            if (obj.has("filePath")) entry["filePath"] = obj.optString("filePath")
                            if (obj.has("targetSender")) entry["targetSender"] = obj.optString("targetSender")
                            list.add(entry)
                        } catch (_: Exception) {}
                    }
                    file.writeText("[]")
                }
            } catch (fb: Exception) {
                Log.e(TAG, "getMediaQueue fallback failed: ${fb.message}")
            }
        }
        return list
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        unregisterDbUpdateReceiver()
        callRecorderChannelHandler?.dispose()
        callRecorderChannelHandler = null
        activeMethodChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
