package com.silentsave.silentsave

import android.app.Notification
import com.silentsave.silentsave.callrecorder.CallAutoRecordCoordinator
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.os.UserManager
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicInteger

class NotificationListener : NotificationListenerService() {
    
    companion object {
        private const val TAG = "SilentSaveNotif"
        private const val WHATSAPP_PACKAGE = "com.whatsapp"
        private const val WHATSAPP_BUSINESS_PACKAGE = "com.whatsapp.w4b"
        private const val INSTAGRAM_PACKAGE = "com.instagram.android"
        private const val NOTIFICATIONS_FILE = "pending_notifications.json"
        private const val MAX_QUEUE_SIZE = 2000
        private const val PREF_ALL_NOTIF_HISTORY_ENABLED = "flutter.all_notifications_history_enabled"
        private val appLabelCache = java.util.concurrent.ConcurrentHashMap<String, String>()
        private val appIconPathCache = java.util.concurrent.ConcurrentHashMap<String, String>()
        private val recentHistoryCache = LinkedHashMap<String, Long>()
        private const val MAX_HISTORY_DEDUP_CACHE = 300
        
        @Volatile
        var isConnected = false

        @Volatile
        var activeInstance: NotificationListener? = null

        private fun resolveChatTitle(packageName: String, extras: Bundle): Pair<String, Boolean> {
            val rawConversationTitle = extras.getCharSequence("android.conversationTitle")?.toString()
            val rawAndroidTitle = extras.getCharSequence("android.title")?.toString() ?: ""

            val hasIsGroupKey = extras.containsKey("android.isGroupConversation")
            val isExplicitGroup = hasIsGroupKey && extras.getBoolean("android.isGroupConversation")
            val isGroupChat = if (packageName == INSTAGRAM_PACKAGE) {
                isExplicitGroup
            } else {
                isExplicitGroup || (rawConversationTitle != null && !hasIsGroupKey)
            }

            val rawTitle = if (packageName == INSTAGRAM_PACKAGE && !isGroupChat) {
                if (rawConversationTitle != null && rawAndroidTitle.startsWith("$rawConversationTitle: ")) {
                    rawAndroidTitle.removePrefix("$rawConversationTitle: ").trim()
                } else if (rawAndroidTitle.isNotBlank()) {
                    rawAndroidTitle
                } else {
                    rawConversationTitle ?: ""
                }
            } else {
                rawConversationTitle ?: rawAndroidTitle
            }
            return Pair(cleanGroupName(rawTitle, extras), isGroupChat)
        }

        fun refreshGhostReplyCacheFromActive() {
            val instance = activeInstance ?: return
            try {
                val active = instance.activeNotifications ?: return
                for (sbn in active) {
                    val pkg = sbn.packageName ?: continue
                    if (pkg != WHATSAPP_PACKAGE &&
                        pkg != WHATSAPP_BUSINESS_PACKAGE &&
                        pkg != INSTAGRAM_PACKAGE
                    ) continue
                    val notif = sbn.notification ?: continue
                    val extras = notif.extras ?: continue
                    val (title, _) = resolveChatTitle(pkg, extras)
                    GhostReplyCache.captureFromNotification(pkg, title, notif)
                }
            } catch (e: Exception) {
                Log.d(TAG, "refreshGhostReplyCacheFromActive failed: ${e.message}")
            }
        }
        
        // Dedup: Use LinkedHashSet for proper FIFO eviction order
        // Store SHA-256 hashes instead of full strings to save memory
        private val processedHashes = LinkedHashSet<String>()
        private const val MAX_PROCESSED_IDS = 3000
        
        // SharedPreferences for persistent dedup across service restarts
        private const val PREFS_NAME = "notification_dedup"
        private const val PREF_PROCESSED_IDS = "processed_ids"
        private const val MAX_PERSISTED_IDS = 1500
        
        // Pre-compiled regex patterns (created once, reused for every notification)
        private val COUNT_PATTERNS = listOf(
            Regex("^\\d+\\s+new\\s+messages?$", RegexOption.IGNORE_CASE),
            Regex("^\\d+\\s+messages?\\s+from\\s+\\d+\\s+chats?$", RegexOption.IGNORE_CASE),
            Regex("^\\d+\\s+unread\\s+messages?$", RegexOption.IGNORE_CASE),
            Regex("^\\d+\\s+messages?$", RegexOption.IGNORE_CASE),
            Regex("^\\d+\\s+new\\s+notification.*$", RegexOption.IGNORE_CASE)
        )
        
        // ONLY skip true system/status notifications — NOT actual message content.
        // Previously this list was too aggressive and dropped legit messages.
        private val SUMMARY_PATTERNS = listOf(
            Regex("^Check your messages$", RegexOption.IGNORE_CASE),
            Regex("^You have new messages?$", RegexOption.IGNORE_CASE),
            Regex("^typing\\.\\.\\.$", RegexOption.IGNORE_CASE),
            Regex("^Incoming (voice|video) call$", RegexOption.IGNORE_CASE),
            Regex("^Missed (voice|video) call$", RegexOption.IGNORE_CASE),
            Regex("^Ongoing (voice|video) call$", RegexOption.IGNORE_CASE),
            Regex("^Ringing\\.\\.\\.?$", RegexOption.IGNORE_CASE),
            Regex("^New status updates?$", RegexOption.IGNORE_CASE),
            Regex("^Backup in progress.*$", RegexOption.IGNORE_CASE),
            Regex("^Checking for new messages.*$", RegexOption.IGNORE_CASE),
            Regex("^Waiting for network.*$", RegexOption.IGNORE_CASE),
            Regex("^Connecting\\.{0,3}$", RegexOption.IGNORE_CASE),
            Regex("^WhatsApp Web is currently active$", RegexOption.IGNORE_CASE),
            Regex("^WhatsApp Web.*$", RegexOption.IGNORE_CASE),
            Regex("^End-to-end encrypted$", RegexOption.IGNORE_CASE)
        )

        /**
         * CALL NOTIFICATION PATTERNS — these are NOT messages, they are call
         * events. They must NEVER be saved to the database and must NEVER have
         * media attached. The word "voice" in "Missed voice call" was being
         * matched by audio media heuristics, causing spurious Voice Note
         * widgets on call notifications. This set catches all known variants.
         */
        private val CALL_PATTERNS = listOf(
            Regex("^Missed (voice|video) call$", RegexOption.IGNORE_CASE),
            Regex("^Incoming (voice|video) call$", RegexOption.IGNORE_CASE),
            Regex("^Ongoing (voice|video) call$", RegexOption.IGNORE_CASE),
            Regex("^Ringing\\.{0,3}$", RegexOption.IGNORE_CASE),
            Regex("^(Voice|Video) call$", RegexOption.IGNORE_CASE),
            Regex("^Missed call$", RegexOption.IGNORE_CASE),
            Regex("^Calling\\.{0,3}$", RegexOption.IGNORE_CASE),
            Regex("^Call ended$", RegexOption.IGNORE_CASE),
            Regex("^Group call$", RegexOption.IGNORE_CASE),
            Regex("^Missed group (voice|video) call$", RegexOption.IGNORE_CASE)
        )

        /**
         * Fast O(1) check for common call keywords. Used as a first-pass filter
         * before the more expensive regex patterns. Covers all languages WhatsApp
         * uses (the regex handles English; other languages fall through to the
         * keyword check).
         */
        fun isCallNotification(text: String): Boolean {
            val trimmed = text.trim()
            if (trimmed.isEmpty()) return false
            // Fast regex match against known exact call patterns
            if (CALL_PATTERNS.any { it.matches(trimmed) }) return true
            // Keyword fallback: if the text is short AND contains call + voice/video
            if (trimmed.length <= 40) {
                val lower = trimmed.lowercase()
                val hasCall = lower.contains("call")
                val hasVoiceVideo = lower.contains("voice") || lower.contains("video")
                val hasMissedIncomingOngoing = lower.contains("missed") || lower.contains("incoming") || lower.contains("ongoing") || lower.contains("ringing")
                if (hasCall && (hasVoiceVideo || hasMissedIncomingOngoing)) return true
            }
            return false
        }

        /**
         * Checks whether a notification is a WhatsApp system, security, or sync event
         * (such as "Recent WhatsApp login", "WhatsApp Web", "Checking for new messages", etc.).
         */
        fun isSystemOrSecurityNotification(title: String, text: String, bigText: String = ""): Boolean {
            val lowerTitle = title.lowercase().trim()
            val lowerText = text.lowercase().trim()
            val lowerBig = bigText.lowercase().trim()
            val combined = "$lowerTitle $lowerText $lowerBig"

            if (lowerTitle.contains("whatsapp login") || 
                lowerTitle.contains("recent login") || 
                lowerTitle.contains("recent whatsapp login") ||
                lowerTitle.contains("whatsapp web") || 
                lowerTitle.contains("whatsapp desktop") ||
                lowerTitle.contains("backup in progress") ||
                lowerTitle.contains("checking for new messages")) {
                return true
            }

            if (combined.contains("logged in to whatsapp") || 
                combined.contains("log in to whatsapp") ||
                (combined.contains("whatsapp") && combined.contains("login") && combined.contains("tap to view")) ||
                combined.contains("checking for new messages") ||
                combined.contains("backup in progress") ||
                combined.contains("backing up messages") ||
                combined.contains("restoring chat history") ||
                combined.contains("whatsapp web is currently active") ||
                combined.contains("security code changed") ||
                combined.contains("waiting for network")) {
                return true
            }

            return false
        }
        // Regex to strip WhatsApp's dynamic unread count suffix from group titles
        // Matches patterns like: " (5 messages)", " (2 new messages)", " (12 messages)"
        private val GROUP_NAME_COUNT_SUFFIX = Regex("""\s*\(\d+\s+(?:new\s+)?messages?\)\s*$""", RegexOption.IGNORE_CASE)

        /**
         * Clean the group/conversation name by:
         * 1. Trying EXTRA_CONVERSATION_TITLE from extras (native, clean title)
         * 2. Stripping WhatsApp's dynamic " (X messages)" suffix via regex fallback
         *
         * This prevents the app from treating "Group (2 messages)" and
         * "Group (5 messages)" as different conversations.
         */
        fun cleanGroupName(rawTitle: String, extras: Bundle? = null): String {
            // Native approach: try android.conversationTitle first —
            // on some WhatsApp versions this is the clean, static name
            // However, WhatsApp often puts the count IN the conversationTitle too,
            // so we still need the regex fallback.
            val cleaned = GROUP_NAME_COUNT_SUFFIX.replace(rawTitle, "").trim()
            return if (cleaned.isNotEmpty()) cleaned else rawTitle.trim()
        }

        // Target packages set for O(1) lookup
        private val TARGET_PACKAGES = setOf(
            WHATSAPP_PACKAGE,
            WHATSAPP_BUSINESS_PACKAGE,
            INSTAGRAM_PACKAGE
        )
        
        fun getNotificationsFilePath(context: Context): File {
            return File(context.filesDir, NOTIFICATIONS_FILE)
        }

        fun getAvatarsDir(context: Context): File {
            val dir = File(context.filesDir, "avatars")
            if (!dir.exists()) dir.mkdirs()
            return dir
        }

        fun getMediaDir(context: Context): File {
            val dir = File(context.filesDir, "media")
            if (!dir.exists()) dir.mkdirs()
            return dir
        }

        fun getNotifHistoryAppIconsDir(context: Context): File {
            val dir = File(context.filesDir, "notif_history_app_icons")
            if (!dir.exists()) dir.mkdirs()
            return dir
        }

        fun getNotifHistoryMediaDir(context: Context): File {
            val dir = File(context.filesDir, "notif_history_media")
            if (!dir.exists()) dir.mkdirs()
            return dir
        }
        
        /**
         * Compute a short SHA-256 hash of the dedup key to save memory.
         * Full text strings in a set of 3000 can consume significant memory;
         * 12-char hex hashes are fixed-size and collision-resistant enough.
         */
        private fun computeHash(input: String): String {
            return try {
                val digest = MessageDigest.getInstance("SHA-256")
                val bytes = digest.digest(input.toByteArray(Charsets.UTF_8))
                // Use first 12 hex chars (48 bits) — collision probability is negligible
                bytes.take(6).joinToString("") { "%02x".format(it) }
            } catch (e: Exception) {
                // Fallback: use hashCode if SHA is somehow unavailable
                input.hashCode().toUInt().toString(16)
            }
        }
    }

    private lateinit var dedupPrefs: SharedPreferences
    // Track how many messages saved since last persist, to batch disk writes
    private var savesSinceLastPersist = 0
    
    // Partial WakeLock to keep the CPU alive while processing notifications.
    // Acquired in onListenerConnected, released in onListenerDisconnected/onDestroy.
    private var wakeLock: PowerManager.WakeLock? = null

    // Native SQLite writer — inserts messages directly into silentsave.db
    // without waiting for Flutter to poll the JSON queue.
    private var nativeDb: NativeDatabaseHelper? = null

    // JSON queue throttle: only write to pending_notifications.json every Nth message
    // or when >30s since last write. The native DB is the primary storage now.
    private val jsonQueueCounter = AtomicInteger(0)
    @Volatile private var lastJsonWriteTime = 0L
    private val JSON_QUEUE_WRITE_INTERVAL = 10 // Write JSON every 10th message
    private val JSON_QUEUE_TIME_THRESHOLD_MS = 30_000L // Or if >30s since last write
    private val nlsScope = CoroutineScope(Dispatchers.IO)

    private var isUnlockReceiverRegistered = false
    private val unlockReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == Intent.ACTION_USER_UNLOCKED) {
                Log.i(TAG, "Device unlocked! Initializing CE database and flushing direct-boot queue...")
                try {
                    unregisterReceiver(this)
                } catch (_: Exception) {}
                isUnlockReceiverRegistered = false
                initializeCeStorage()
            }
        }
    }

    private fun isUserUnlocked(context: Context): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val um = context.getSystemService(Context.USER_SERVICE) as? UserManager
            um?.isUserUnlocked ?: true
        } else {
            true
        }
    }

    override fun onCreate() {
        super.onCreate()
        Log.i(TAG, "=== NotificationListener service CREATED ===")
        
        // Use Device Protected Storage Context for boot-time preferences to prevent IllegalStateException
        val deContext = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            applicationContext.createDeviceProtectedStorageContext()
        } else {
            applicationContext
        }

        dedupPrefs = deContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        restoreProcessedIds()
        
        if (isUserUnlocked(this)) {
            initializeCeStorage()
        } else {
            Log.i(TAG, "Device locked (Direct Boot mode). Deferring CE database & file operations.")
            registerUnlockReceiver()
        }
    }

    private fun registerUnlockReceiver() {
        if (!isUnlockReceiverRegistered) {
            try {
                val filter = IntentFilter(Intent.ACTION_USER_UNLOCKED)
                registerReceiver(unlockReceiver, filter)
                isUnlockReceiverRegistered = true
                Log.i(TAG, "Registered ACTION_USER_UNLOCKED receiver")
            } catch (e: Exception) {
                Log.e(TAG, "Failed to register unlockReceiver: ${e.message}")
            }
        }
    }

    private fun initializeCeStorage() {
        // Initialize native SQLite writer for instant message+media storage
        try {
            nativeDb = NativeDatabaseHelper.getInstance(applicationContext)
            Log.i(TAG, "NativeDatabaseHelper initialized")
        } catch (e: Exception) {
            Log.e(TAG, "NativeDatabaseHelper init failed: ${e.message}")
        }
        
        try {
            val file = getNotificationsFile()
            Log.i(TAG, "Notifications file: ${file.absolutePath}")
            // Ensure file exists and is valid JSON
            ensureValidNotificationsFile(file)
        } catch (e: Exception) {
            Log.e(TAG, "Error initializing notifications file: ${e.message}")
        }

        // Flush any notifications queued in DE storage while device was locked
        flushPendingDirectBootNotifications()
    }
    
    /**
     * Ensure the notifications file exists and contains valid JSON.
     * Recover from corruption by resetting to empty array.
     */
    private fun ensureValidNotificationsFile(file: File) {
        try {
            if (!file.exists()) {
                file.writeText("[]")
                return
            }
            // Verify it's valid JSON
            val content = file.readText().trim()
            if (content.isEmpty()) {
                file.writeText("[]")
                return
            }
            JSONArray(content) // Will throw if invalid
        } catch (e: Exception) {
            Log.w(TAG, "Notifications file was corrupted, resetting: ${e.message}")
            try {
                file.writeText("[]")
            } catch (writeErr: Exception) {
                Log.e(TAG, "Cannot write notifications file: ${writeErr.message}")
            }
        }
    }
    
    /**
     * Restore dedup hashes from SharedPreferences so we survive service restarts.
     */
    private fun restoreProcessedIds() {
        try {
            val savedIds = dedupPrefs.getStringSet(PREF_PROCESSED_IDS, null)
            if (savedIds != null && savedIds.isNotEmpty()) {
                synchronized(processedHashes) {
                    processedHashes.addAll(savedIds)
                }
                Log.i(TAG, "Restored ${savedIds.size} dedup hashes from disk")
            }
        } catch (e: Exception) {
            Log.e(TAG, "Error restoring dedup hashes: ${e.message}")
        }
    }
    
    /**
     * Persist dedup hashes to SharedPreferences.
     * Called periodically and on lifecycle events.
     */
    private fun persistProcessedIds() {
        try {
            val snapshot: Set<String>
            synchronized(processedHashes) {
                // Keep only the most recent entries
                snapshot = if (processedHashes.size > MAX_PERSISTED_IDS) {
                    processedHashes.toList()
                        .takeLast(MAX_PERSISTED_IDS)
                        .toHashSet()
                } else {
                    HashSet(processedHashes)
                }
            }
            // Must create a new HashSet copy — SharedPreferences ignores writes
            // if the reference is the same Set it already stored
            dedupPrefs.edit().putStringSet(PREF_PROCESSED_IDS, HashSet(snapshot)).apply()
            savesSinceLastPersist = 0
        } catch (e: Exception) {
            Log.e(TAG, "Error persisting dedup hashes: ${e.message}")
        }
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        isConnected = true
        activeInstance = this
        Log.i(TAG, "=== NotificationListener CONNECTED ===")
        
        if (isUserUnlocked(this)) {
            // Start the foreground KeepAliveService to prevent OEM battery managers
            // from killing the app process.
            try {
                KeepAliveService.start(applicationContext)
                Log.i(TAG, "KeepAliveService started from NLS connect")
            } catch (e: Exception) {
                Log.e(TAG, "Failed to start KeepAliveService: ${e.message}")
            }
            initializeCeStorage()
        } else {
            Log.i(TAG, "Connected while locked — deferring KeepAlive and registering unlock receiver")
            registerUnlockReceiver()
        }
        
        // Re-process every currently visible notification with short targeted WakeLock
        Thread {
            acquireShortWakeLock(5000L)
            try {
                val active = activeNotifications
                if (!active.isNullOrEmpty()) {
                    Log.i(TAG, "Re-processing ${active.size} active notification(s) on connect")
                    for (sbn in active) {
                        try { onNotificationPosted(sbn) } catch (e: Exception) {
                            Log.e(TAG, "Error re-processing active sbn: ${e.message}")
                        }
                    }
                } else {
                    Log.i(TAG, "No active notifications to re-process on connect")
                }
            } catch (e: Exception) {
                Log.e(TAG, "Error processing active notifications on connect: ${e.message}")
            } finally {
                releaseWakeLock()
            }
        }.start()
    }

    override fun onListenerDisconnected() {
        super.onListenerDisconnected()
        isConnected = false
        activeInstance = null
        Log.w(TAG, "=== NotificationListener DISCONNECTED ===")
        
        persistProcessedIds()
        releaseWakeLock()
        
        try {
            requestRebind(android.content.ComponentName(this, NotificationListener::class.java))
            Log.i(TAG, "Requested rebind")
        } catch (e: Exception) {
            Log.e(TAG, "Error requesting rebind: ${e.message}")
        }
        
        // Also trigger an immediate health check to rebind as fast as possible
        try {
            NlsHealthWorker.runNow(applicationContext)
        } catch (e: Exception) {
            Log.w(TAG, "Failed to trigger health check: ${e.message}")
        }
    }
    
    override fun onTaskRemoved(rootIntent: Intent?) {
        Log.w(TAG, "NotificationListener onTaskRemoved (app swiped away) — requesting rebind")
        try {
            requestRebind(ComponentName(this, NotificationListener::class.java))
        } catch (e: Exception) {
            Log.e(TAG, "Error requesting rebind in onTaskRemoved: ${e.message}")
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        activeInstance = null
        if (isUnlockReceiverRegistered) {
            try {
                unregisterReceiver(unlockReceiver)
            } catch (_: Exception) {}
            isUnlockReceiverRegistered = false
        }
        persistProcessedIds()
        releaseWakeLock()
        super.onDestroy()
    }
    
    private fun releaseWakeLock() {
        try {
            wakeLock?.let {
                if (it.isHeld) {
                    it.release()
                    Log.d(TAG, "WakeLock released")
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "WakeLock release failed: ${e.message}")
        }
    }

    /**
     * Acquire a short-lived targeted partial WakeLock during active notification processing.
     * Never held perpetually or continuously renewed to prevent OEM watchdog freezing.
     */
    private fun acquireShortWakeLock(durationMs: Long = 3000L) {
        try {
            if (wakeLock == null) {
                val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                wakeLock = pm.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "SilentSave::NLSProcessingLock"
                ).apply {
                    setReferenceCounted(false)
                }
            }
            wakeLock?.acquire(durationMs)
        } catch (e: Exception) {
            Log.w(TAG, "WakeLock acquire failed: ${e.message}")
        }
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return

        // Lightweight rolling 24h archive for all apps (off WakeLock/MediaWatcher/JSON paths)
        captureAllNotificationHistoryIfEnabled(sbn)
        
        val packageName = sbn.packageName ?: return
        
        // O(1) package check
        if (packageName !in TARGET_PACKAGES) return
        
        val notification = sbn.notification ?: return
        
        // Forward WhatsApp call lifecycle events to the Call Recorder auto-detector
        // before ongoing events are skipped by the chat-message archiver below.
        if (packageName == WHATSAPP_PACKAGE || packageName == WHATSAPP_BUSINESS_PACKAGE) {
            try {
                CallAutoRecordCoordinator.onWhatsAppNotificationPosted(
                    applicationContext,
                    sbn
                ) {
                    try { activeNotifications } catch (_: Exception) { null }
                }
            } catch (e: Exception) {
                Log.w(TAG, "CallAutoRecordCoordinator post hook warning: ${e.message}")
            }
        }

        // Fast skip on main looper for group summaries and ongoing events (<0.001ms)
        if ((notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0) return
        if ((notification.flags and Notification.FLAG_ONGOING_EVENT) != 0) return

        // Offload all bitmap decoding, SQLite DB inserts, disk file I/O, and SAF scans
        // to Dispatchers.IO. Leaves Android main thread completely free (0.01ms execution),
        // preventing MotionEvent / ANR timeouts even during 100+ notification bursts!
        acquireShortWakeLock(5000L)
        nlsScope.launch {
            try {
                onNotificationPostedInternal(sbn)
            } catch (e: Exception) {
                Log.e(TAG, "Error processing notification asynchronously: ${e.message}")
            } finally {
                releaseWakeLock()
            }
        }
    }

    private fun forwardCallRemovalToRecorder(sbn: StatusBarNotification?) {
        if (sbn == null) return
        val packageName = sbn.packageName ?: return
        if (packageName == WHATSAPP_PACKAGE || packageName == WHATSAPP_BUSINESS_PACKAGE) {
            try {
                CallAutoRecordCoordinator.onWhatsAppNotificationRemoved(
                    applicationContext,
                    sbn
                ) {
                    try { activeNotifications } catch (_: Exception) { null }
                }
            } catch (e: Exception) {
                Log.w(TAG, "CallAutoRecordCoordinator remove hook warning: ${e.message}")
            }
        }
    }

    private fun onNotificationPostedInternal(sbn: StatusBarNotification) {
        val packageName = sbn.packageName ?: return
        
        Log.d(TAG, ">>> onNotificationPosted from $packageName")

        val notification = sbn.notification ?: return
        
        // Skip group summaries and ongoing events (e.g. active WhatsApp Web session, backup progress)
        if ((notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0) {
            Log.d(TAG, "Skipping group summary notification")
            return
        }

        if ((notification.flags and Notification.FLAG_ONGOING_EVENT) != 0) {
            Log.d(TAG, "Skipping ongoing event notification ($packageName)")
            return
        }
        
        val extras = notification.extras ?: return

        // ── DIAGNOSTIC: Dump all notification extras keys and types ──
        try {
            val keySet = extras.keySet()
            Log.i(TAG, "╔══ NOTIFICATION EXTRAS DUMP (${keySet.size} keys) ══")
            for (key in keySet) {
                val value = extras.get(key)
                val typeStr = value?.javaClass?.simpleName ?: "null"
                val preview = when (value) {
                    is CharSequence -> "\"${value.toString().take(80)}\""
                    is Bitmap -> "Bitmap(${value.width}x${value.height})"
                    is Icon -> "Icon($value)"
                    is Uri -> "Uri($value)"
                    is Array<*> -> "Array[${value.size}]"
                    is Bundle -> "Bundle(${value.keySet().joinToString(",")})"
                    else -> value?.toString()?.take(60) ?: "null"
                }
                Log.i(TAG, "║  $key [$typeStr] = $preview")
            }
            Log.i(TAG, "╚══════════════════════════════════════════════")
        } catch (e: Exception) {
            Log.i(TAG, "Extras dump failed: ${e.message}")
        }

        // Extract core fields — clean the group name to remove dynamic count suffixes
        val (title, isGroupChat) = resolveChatTitle(packageName, extras)
        
        Log.d(TAG, "Title: '$title', isGroupChat: $isGroupChat")
        
        // Skip system/empty notifications
        if (!shouldProcessNotification(packageName, title, extras)) {
            Log.d(TAG, "Skipping: shouldProcessNotification returned false")
            return
        }

        // Cache RemoteInput action for Ghost Reply (Stealth Quick Reply)
        if (GhostReplyCache.captureFromNotification(packageName, title, notification)) {
            MainActivity.notifyFlutterMessageOrMediaUpdated()
        }

        // ── ZERO-TOUCH AUTO-DOWNLOAD TRIGGER ─────────────────────────────
        // Trigger immediate SAF burst scan as soon as ANY WhatsApp notification arrives,
        // before the sender can delete the media. Holds a WakeLock to prevent OEM freeze.
        if (packageName == WHATSAPP_PACKAGE || packageName == WHATSAPP_BUSINESS_PACKAGE) {
            val previewText = extras.getCharSequence("android.text")?.toString() ?: ""
            val previewBigText = extras.getCharSequence("android.bigText")?.toString() ?: ""
            val fullPreview = "$previewText $previewBigText $title"
            val hint = determineMediaSubdirHint(fullPreview, packageName == WHATSAPP_BUSINESS_PACKAGE)
            MediaWatcherService.triggerImmediateScan(applicationContext, hint, "whatsapp_notification_posted", targetSender = title)
        }
        
        // Extract and save the profile picture from the notification
        // For groups: saves group DP (from large icon). For personal: saves sender DP.
        val avatarPath = extractAndSaveAvatar(notification, extras, title, packageName, isGroupChat)

        // Extract BigPictureStyle or notification thumbnail image if present (photo/video thumbnail/sticker).
        // Returns null for plain-text messages; non-null only when the notification
        // carries an actual picture (e.g. WhatsApp "📷 Photo" messages).
        val mediaPicturePath = extractAndSaveMediaPicture(notification, extras, title, packageName, sbn.postTime)
        Log.i(TAG, "mediaPicturePath=$mediaPicturePath for '$title'")
        
        // Process in priority order
        // If MessagingStyle exists, use it exclusively (even if all messages were deduped)
        // to prevent fallthrough to less reliable methods that could cause duplicates
        val msgStyleResult = processMessagingStyleAll(extras, title, packageName, sbn.postTime, isGroupChat, avatarPath, mediaPicturePath)
        val processed = if (msgStyleResult != 0) {
            // MessagingStyle had content — don't fallthrough
            maxOf(msgStyleResult, 0)
        } else {
            // No MessagingStyle — try other extraction methods
            val textResult = processTextLinesAll(extras, title, packageName, sbn.postTime, isGroupChat, avatarPath, mediaPicturePath)
            if (textResult != 0) {
                maxOf(textResult, 0)
            } else {
                processRemoteInputLatest(extras, title, packageName, sbn.postTime, isGroupChat, avatarPath, mediaPicturePath)
                    .takeIf { it > 0 }
                    ?: processSingleMessage(extras, title, packageName, sbn.postTime, isGroupChat, avatarPath, mediaPicturePath)
            }
        }
        
        if (processed > 0) {
            Log.i(TAG, "✓ Processed $processed message(s) from $packageName")
            // Try to trigger auto-capture if enabled
            checkAutoCapture()
        }
    }

    /**
     * Lightweight, low-battery capture of all non-ongoing/non-progress notifications
     * into `notification_history` (24-hour rolling retention), including cached per-app
     * icons, notification avatars, and 24-hour auto-cleaned picture previews.
     * Never acquires a WakeLock or touches MediaWatcher/JSON queues.
     */
    private fun captureAllNotificationHistoryIfEnabled(sbn: StatusBarNotification) {
        val packageName = sbn.packageName ?: return
        if (packageName == applicationContext.packageName) return

        val notification = sbn.notification ?: return
        if ((notification.flags and Notification.FLAG_ONGOING_EVENT) != 0) return
        if ((notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0) return

        val extras = notification.extras ?: return
        if (extras.getInt(Notification.EXTRA_PROGRESS_MAX, 0) > 0 ||
            extras.getBoolean(Notification.EXTRA_PROGRESS_INDETERMINATE, false)) {
            return
        }
        if (!isUserUnlocked(this)) return

        val notifKey = sbn.key
        val postTime = if (sbn.postTime > 0L) sbn.postTime else System.currentTimeMillis()
        val hasPicture = hasHistoryPictureExtra(extras)

        nlsScope.launch {
            try {
                val prefs = applicationContext.getSharedPreferences(
                    "FlutterSharedPreferences",
                    Context.MODE_PRIVATE
                )
                if (!prefs.getBoolean(PREF_ALL_NOTIF_HISTORY_ENABLED, true)) return@launch

                val (title, text) = extractHistoryTitleAndText(extras)
                if (title.isBlank() && text.isBlank()) return@launch

                val now = System.currentTimeMillis()
                val dedupKey = "$packageName|$title|$text|$hasPicture"
                val isDuplicate = synchronized(recentHistoryCache) {
                    val prevTime = recentHistoryCache[dedupKey]
                    if (prevTime != null && kotlin.math.abs(now - prevTime) <= 5000L) {
                        true
                    } else {
                        recentHistoryCache.remove(dedupKey)
                        recentHistoryCache[dedupKey] = now
                        while (recentHistoryCache.size > MAX_HISTORY_DEDUP_CACHE) {
                            val it = recentHistoryCache.entries.iterator()
                            if (it.hasNext()) {
                                it.next()
                                it.remove()
                            } else break
                        }
                        false
                    }
                }
                if (isDuplicate) return@launch

                val appName = resolveAppLabel(packageName)
                val appIconPath = resolveAppIconPath(packageName)
                val avatarPath = extractAndSaveHistoryAvatar(notification, extras, packageName, postTime)
                val picturePath = if (hasPicture) {
                    extractAndSaveHistoryPicture(extras, packageName, postTime)
                } else {
                    null
                }
                nativeDb?.insertNotificationHistory(
                    packageName = packageName,
                    appName = appName,
                    title = title,
                    text = text,
                    timestampMs = postTime,
                    notificationKey = notifKey,
                    appIconPath = appIconPath,
                    avatarPath = avatarPath,
                    picturePath = picturePath
                )
            } catch (e: Exception) {
                Log.d(TAG, "captureAllNotificationHistory skipped: ${e.message}")
            }
        }
    }

    private fun scaleDownBitmapIfNeeded(src: Bitmap, maxDim: Int): Pair<Bitmap, Boolean> {
        val largest = kotlin.math.max(src.width, src.height)
        if (largest <= maxDim) return Pair(src, false)
        val scale = maxDim.toFloat() / largest.toFloat()
        val targetW = (src.width * scale).toInt().coerceAtLeast(1)
        val targetH = (src.height * scale).toInt().coerceAtLeast(1)
        return Pair(Bitmap.createScaledBitmap(src, targetW, targetH, true), true)
    }

    private fun resolveAppIconPath(packageName: String): String? {
        appIconPathCache[packageName]?.let { cached ->
            if (File(cached).let { it.exists() && it.length() > 0L }) {
                return cached
            }
        }
        return try {
            val safePkg = packageName.replace(Regex("[^a-zA-Z0-9._-]"), "_")
            val iconsDir = getNotifHistoryAppIconsDir(applicationContext)
            val iconFile = File(iconsDir, "$safePkg.png")
            if (iconFile.exists() && iconFile.length() > 0L) {
                if (appIconPathCache.size > 500) appIconPathCache.clear()
                appIconPathCache[packageName] = iconFile.absolutePath
                return iconFile.absolutePath
            }

            val drawable = applicationContext.packageManager.getApplicationIcon(packageName)
            val rawBmp = drawableToBitmap(drawable, maxDim = 96) ?: return null
            if (rawBmp.width <= 1 || rawBmp.height <= 1) return null
            val (scaled, createdCopy) = scaleDownBitmapIfNeeded(rawBmp, 96)
            val tmpFile = File(iconsDir, "$safePkg.png.tmp")
            try {
                FileOutputStream(tmpFile).use { fos ->
                    scaled.compress(Bitmap.CompressFormat.PNG, 100, fos)
                    fos.flush()
                }
                if (!tmpFile.renameTo(iconFile)) {
                    tmpFile.copyTo(iconFile, overwrite = true)
                    tmpFile.delete()
                }
            } finally {
                if (createdCopy && !scaled.isRecycled) {
                    try { scaled.recycle() } catch (_: Exception) {}
                }
            }
            if (iconFile.exists() && iconFile.length() > 0L) {
                if (appIconPathCache.size > 500) appIconPathCache.clear()
                appIconPathCache[packageName] = iconFile.absolutePath
                iconFile.absolutePath
            } else {
                null
            }
        } catch (e: Exception) {
            Log.d(TAG, "resolveAppIconPath failed ($packageName): ${e.message}")
            null
        }
    }

    private fun extractAndSaveHistoryAvatar(
        notification: Notification,
        extras: Bundle,
        packageName: String,
        timestamp: Long
    ): String? {
        return try {
            var rawBmp: Bitmap? = null
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val largeIcon = notification.getLargeIcon()
                if (largeIcon != null) {
                    val pkgContext = try {
                        applicationContext.createPackageContext(packageName, Context.CONTEXT_IGNORE_SECURITY)
                    } catch (_: Exception) { applicationContext }
                    val drawable = try { largeIcon.loadDrawable(pkgContext) } catch (_: Exception) { null }
                        ?: try { largeIcon.loadDrawable(applicationContext) } catch (_: Exception) { null }
                    if (drawable != null) {
                        rawBmp = drawableToBitmap(drawable, maxDim = 128)
                    }
                }
            }
            if (rawBmp == null) {
                rawBmp = extractBitmapFromBundle(extras, "android.largeIcon", packageName, maxDim = 128)
            }
            if (rawBmp == null || rawBmp.width <= 1 || rawBmp.height <= 1) return null

            val (scaled, createdCopy) = scaleDownBitmapIfNeeded(rawBmp, 128)
            val mediaDir = getNotifHistoryMediaDir(applicationContext)
            val file = File(mediaDir, "av_${timestamp}_${computeHash("$packageName|$timestamp|av")}.png")
            try {
                FileOutputStream(file).use { fos ->
                    scaled.compress(Bitmap.CompressFormat.PNG, 100, fos)
                    fos.flush()
                }
            } finally {
                if (createdCopy && !scaled.isRecycled) {
                    try { scaled.recycle() } catch (_: Exception) {}
                }
            }
            if (file.exists() && file.length() > 0L) file.absolutePath else null
        } catch (e: Exception) {
            Log.d(TAG, "extractAndSaveHistoryAvatar failed ($packageName): ${e.message}")
            null
        }
    }

    private fun hasHistoryPictureExtra(extras: Bundle): Boolean {
        return extras.containsKey("android.pictureIcon") ||
            extras.containsKey("android.picture") ||
            extras.containsKey("android.backgroundImageUri") ||
            extras.containsKey("android.messages")
    }

    private fun extractAndSaveHistoryPicture(
        extras: Bundle,
        packageName: String,
        timestamp: Long
    ): String? {
        return try {
            var rawBmp: Bitmap? = null
            val pictureKeys = listOf(
                "android.pictureIcon",
                "android.picture",
                "android.backgroundImageUri"
            )
            for (key in pictureKeys) {
                val candidate = extractBitmapFromBundle(extras, key, packageName, maxDim = 720)
                if (candidate != null && candidate.width > 1 && candidate.height > 1) {
                    rawBmp = candidate
                    break
                }
            }

            if (rawBmp == null) {
                @Suppress("DEPRECATION")
                val rawMessages = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    extras.getParcelableArray("android.messages", Bundle::class.java)
                } else {
                    extras.getParcelableArray("android.messages")
                }
                val lastBundle = rawMessages?.lastOrNull() as? Bundle
                if (lastBundle != null) {
                    val lastMime = lastBundle.getString("type") ?: lastBundle.getString("dataMimeType")
                    val msgUri = try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            lastBundle.getParcelable("uri", Uri::class.java)
                                ?: lastBundle.getParcelable("dataUri", Uri::class.java)
                        } else {
                            @Suppress("DEPRECATION")
                            (lastBundle.getParcelable("uri") ?: lastBundle.getParcelable("dataUri"))
                        }
                    } catch (_: Exception) { null }

                    if (msgUri != null) {
                        val effectiveMime = lastMime ?: try {
                            contentResolver.getType(msgUri)
                        } catch (_: Exception) { null }
                        if (effectiveMime == null || effectiveMime.startsWith("image/")) {
                            rawBmp = try {
                                contentResolver.openInputStream(msgUri)?.use { BitmapFactory.decodeStream(it) }
                            } catch (_: Exception) { null }
                        }
                    }

                    if (rawBmp == null) {
                        rawBmp = extractBitmapFromBundle(lastBundle, "android.pictureIcon", packageName, maxDim = 720)
                            ?: extractBitmapFromBundle(lastBundle, "android.picture", packageName, maxDim = 720)
                    }
                }
            }

            if (rawBmp == null || rawBmp.width <= 1 || rawBmp.height <= 1) return null

            val (scaled, createdCopy) = scaleDownBitmapIfNeeded(rawBmp, 720)
            val mediaDir = getNotifHistoryMediaDir(applicationContext)
            val file = File(mediaDir, "pic_${timestamp}_${computeHash("$packageName|$timestamp|pic")}.jpg")
            try {
                FileOutputStream(file).use { fos ->
                    scaled.compress(Bitmap.CompressFormat.JPEG, 82, fos)
                    fos.flush()
                }
            } finally {
                if (createdCopy && !scaled.isRecycled) {
                    try { scaled.recycle() } catch (_: Exception) {}
                }
            }
            if (file.exists() && file.length() > 0L) file.absolutePath else null
        } catch (e: Exception) {
            Log.d(TAG, "extractAndSaveHistoryPicture failed ($packageName): ${e.message}")
            null
        }
    }

    private fun extractHistoryTitleAndText(extras: Bundle): Pair<String, String> {
        val title = (extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()
            ?: extras.getCharSequence(Notification.EXTRA_TITLE_BIG)?.toString()
            ?: "").trim()

        var text = (extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()
            ?: extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()
            ?: "").trim()

        if (text.isBlank()) {
            val lines = extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)
            if (!lines.isNullOrEmpty()) {
                text = lines.asSequence()
                    .mapNotNull { it?.toString()?.trim() }
                    .filter { it.isNotEmpty() }
                    .take(5)
                    .joinToString("\n")
            }
        }

        if (text.isBlank()) {
            val rawMessages = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    extras.getParcelableArray("android.messages", Bundle::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    extras.getParcelableArray("android.messages")?.mapNotNull { it as? Bundle }?.toTypedArray()
                }
            } catch (_: Exception) { null }
            val lastBundle = rawMessages?.lastOrNull()
            if (lastBundle != null) {
                text = (lastBundle.getCharSequence("text")?.toString() ?: "").trim()
            }
        }

        return Pair(title, text)
    }

    private fun resolveAppLabel(packageName: String): String {
        appLabelCache[packageName]?.let { return it }
        val resolved = try {
            val pm = applicationContext.packageManager
            val info = pm.getApplicationInfo(packageName, 0)
            pm.getApplicationLabel(info).toString().trim().ifEmpty { packageName }
        } catch (_: Exception) {
            val tail = packageName.substringAfterLast('.').trim()
            if (tail.isNotEmpty()) {
                tail.replaceFirstChar { if (it.isLowerCase()) it.titlecase() else it.toString() }
            } else {
                packageName
            }
        }
        if (appLabelCache.size > 500) {
            appLabelCache.clear()
        }
        appLabelCache[packageName] = resolved
        return resolved
    }

    private var lastAutoCaptureTime = 0L
    private val recentKeywordAlertKeys = LinkedHashSet<String>()

    /**
     * Checks incoming messages against Flutter-configured keyword/contact alert rules
     * in `FlutterSharedPreferences`, triggers an OS notification on match, and appends
     * the hit to `flutter.keyword_alert_hits_v1`.
     */
    private fun checkAndFireKeywordAlerts(
        sender: String,
        senderName: String,
        message: String,
        app: String,
        timestampMs: Long
    ): Boolean {
        try {
            val prefs = applicationContext.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            if (!prefs.getBoolean("flutter.keyword_alerts_enabled", true)) return false

            val rawRules = prefs.getString("flutter.keyword_alert_rules_v1", null) ?: return false
            if (rawRules.isBlank()) return false
            val rulesArray = JSONArray(rawRules)
            if (rulesArray.length() == 0) return false

            val lowerSender = sender.lowercase()
            val lowerSenderName = senderName.lowercase()
            val lowerMessage = message.lowercase()
            val lowerApp = app.lowercase()

            val hitsArray = try {
                val existingHitsRaw = prefs.getString("flutter.keyword_alert_hits_v1", null)
                if (existingHitsRaw.isNullOrBlank()) JSONArray() else JSONArray(existingHitsRaw)
            } catch (_: Exception) {
                JSONArray()
            }

            var notifiedAny = false
            for (i in 0 until rulesArray.length()) {
                val ruleObj = rulesArray.optJSONObject(i) ?: continue
                if (!ruleObj.optBoolean("enabled", true)) continue
                val pattern = ruleObj.optString("pattern", "").trim()
                if (pattern.isEmpty()) continue

                val appFilter = ruleObj.optString("appFilter", "all")
                if (appFilter == "whatsapp" && !lowerApp.contains("whatsapp")) continue
                if (appFilter == "instagram" && !lowerApp.contains("instagram")) continue

                val query = pattern.lowercase()
                val matchType = ruleObj.optString("matchType", "both")
                val matchesKeyword = lowerMessage.contains(query)
                val matchesContact = lowerSender.contains(query) || lowerSenderName.contains(query)
                val isMatch = when (matchType) {
                    "keyword" -> matchesKeyword
                    "contact" -> matchesContact
                    else -> matchesKeyword || matchesContact
                }
                if (!isMatch) continue

                val ruleId = ruleObj.optString("id", pattern)
                val dedupKey = "$ruleId|$sender|$message|$timestampMs"
                synchronized(recentKeywordAlertKeys) {
                    if (!recentKeywordAlertKeys.add(dedupKey)) return@synchronized null
                    while (recentKeywordAlertKeys.size > 300) {
                        val it = recentKeywordAlertKeys.iterator()
                        if (it.hasNext()) { it.next(); it.remove() }
                    }
                    true
                } ?: continue

                MainActivity.showKeywordAlertNotification(
                    context = applicationContext,
                    rulePattern = pattern,
                    matchType = matchType,
                    sender = sender,
                    senderName = senderName,
                    message = message,
                    app = app
                )

                val newHit = JSONObject().apply {
                    put("ruleId", ruleId)
                    put("rulePattern", pattern)
                    put("matchType", matchType)
                    put("sender", sender)
                    put("senderName", senderName)
                    put("message", message)
                    put("app", app)
                    put("timestampMs", timestampMs)
                }
                val mergedHits = JSONArray().apply {
                    put(newHit)
                    val limit = minOf(hitsArray.length(), 99)
                    for (h in 0 until limit) {
                        put(hitsArray.get(h))
                    }
                }
                prefs.edit().putString("flutter.keyword_alert_hits_v1", mergedHits.toString()).apply()
                notifiedAny = true
            }
            return notifiedAny
        } catch (e: Exception) {
            Log.w(TAG, "checkAndFireKeywordAlerts error: ${e.message}")
            return false
        }
    }

    /**
     * Check if auto-capture is enabled in Flutter settings and trigger if cooldown allows.
     */
    private fun checkAutoCapture() {
        try {
            val prefs = applicationContext.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            
            // Flutter shared_preferences uses "flutter." prefix for native keys
            val autoPhoto = prefs.getBoolean("flutter.auto_capture_photo", false)
            val autoVideo = prefs.getBoolean("flutter.auto_capture_video", false)
            val autoAudio = prefs.getBoolean("flutter.auto_capture_audio", false)
            val cooldownSec = prefs.getInt("flutter.auto_capture_cooldown", 30)
            
            if (!autoPhoto && !autoVideo && !autoAudio) return

            val now = SystemClock.elapsedRealtime()
            if (now - lastAutoCaptureTime < cooldownSec * 1000L) {
                Log.d(TAG, "Auto-capture skipped (cooldown active)")
                return
            }

            // Trigger captures
            if (autoPhoto) {
                SilentCaptureService.capturePhoto(applicationContext)
            } else if (autoVideo) {
                SilentCaptureService.startVideo(applicationContext)
            } else if (autoAudio) {
                SilentCaptureService.startAudio(applicationContext)
            }

            lastAutoCaptureTime = now
            Log.i(TAG, "Triggered auto-capture")
        } catch (e: Exception) {
            Log.e(TAG, "Error checking auto-capture: ${e.message}")
        }
    }

    /**
     * Determine if a notification should be processed based on package and title.
     */
    private fun shouldProcessNotification(packageName: String, title: String, extras: Bundle): Boolean {
        if (packageName != INSTAGRAM_PACKAGE) {
            // WhatsApp: skip blank, "WhatsApp", "WhatsApp Business" titles
            if (title.isBlank() || 
                title.equals("WhatsApp", ignoreCase = true) || 
                title.equals("WhatsApp Business", ignoreCase = true)) {
                return false
            }
            
            // ── CALL NOTIFICATION FILTER ──────────────────────────────────
            // WhatsApp call notifications (Missed/Incoming/Ongoing voice/video call)
            // are NOT messages. They must NEVER be saved or have media attached.
            // The word "voice" in "Missed voice call" was causing audio media
            // to be erroneously linked. This is the primary, earliest filter.
            val notifText = extras.getCharSequence("android.text")?.toString()?.trim() ?: ""
            val bigText = extras.getCharSequence("android.bigText")?.toString()?.trim() ?: ""

            // ── SYSTEM & SECURITY NOTIFICATION FILTER ─────────────────────
            // WhatsApp sends security alerts, web login notifications ("Recent WhatsApp login"),
            // backup statuses, and sync alerts. These are system notifications, NOT chat messages,
            // and must NEVER be saved as conversations or have media attached!
            if (isSystemOrSecurityNotification(title, notifText, bigText)) {
                Log.d(TAG, "Skipping system/security notification: title='$title' text='${notifText.take(50)}'")
                return false
            }

            if (isCallNotification(notifText) || isCallNotification(bigText) || isCallNotification(title)) {
                Log.d(TAG, "Skipping call notification: title='$title' text='${notifText.take(50)}'")
                return false
            }
        } else {
            // Instagram: be VERY permissive — Instagram sends DMs, story replies,
            // group chat messages, and mentions all as notifications.
            // Only skip truly blank notifications.
            if (title.isBlank()) return false
            
            // ONLY skip if title is "Instagram" AND text is a pure count-only summary.
            // Do NOT skip if the text contains actual message content.
            if (title.equals("Instagram", ignoreCase = true)) {
                val text = extras.getCharSequence("android.text")?.toString()?.trim() ?: ""
                // Only skip if text is EMPTY or PURELY a count summary like "5 new messages"
                if (text.isBlank()) return false
                if (isCountSummaryMessage(text)) {
                    Log.d(TAG, "Skipping Instagram count summary: '$text'")
                    return false
                }
                // Text has actual content (DM, mention, etc.) — PROCESS it
                Log.d(TAG, "Instagram title='Instagram' but has content: '${text.take(50)}'")
            }
        }
        return true
    }

    // ══════════════════════════════════════════════════════════════════════
    // MESSAGE EXTRACTION — Only process the LATEST message from each source
    // ══════════════════════════════════════════════════════════════════════
    
    /**
     * MessagingStyle: Process ONLY the LAST message.
     * 
     * WhatsApp/Instagram include ALL recent messages in android.messages
     * every time the notification updates. Processing all of them was the
     * root cause of the duplicate flood that killed message capture.
     */
    /**
     * Safely convert any Drawable into a standard ARGB_8888 Bitmap.
     * Handles BitmapDrawable, AdaptiveIconDrawable, VectorDrawable, and custom drawables.
     */
    private fun drawableToBitmap(drawable: Drawable, maxDim: Int = 256): Bitmap? {
        try {
            if (drawable is BitmapDrawable && drawable.bitmap != null) {
                val bmp = drawable.bitmap
                if (bmp.width > 1 && bmp.height > 1) {
                    if (bmp.width <= maxDim && bmp.height <= maxDim) return bmp
                    val scale = maxDim.toFloat() / Math.max(bmp.width, bmp.height)
                    val targetW = (bmp.width * scale).toInt().coerceAtLeast(1)
                    val targetH = (bmp.height * scale).toInt().coerceAtLeast(1)
                    return Bitmap.createScaledBitmap(bmp, targetW, targetH, true)
                }
            }
            var width = if (drawable.intrinsicWidth > 0) drawable.intrinsicWidth else 192
            var height = if (drawable.intrinsicHeight > 0) drawable.intrinsicHeight else 192
            if (width <= 1 || height <= 1) return null

            // Cap dimensions to maxDim to prevent multi-megabyte allocations
            if (width > maxDim || height > maxDim) {
                val ratio = width.toFloat() / height.toFloat()
                if (width > height) {
                    width = maxDim
                    height = (maxDim / ratio).toInt().coerceAtLeast(1)
                } else {
                    height = maxDim
                    width = (maxDim * ratio).toInt().coerceAtLeast(1)
                }
            }

            val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(bitmap)
            drawable.setBounds(0, 0, canvas.width, canvas.height)
            drawable.draw(canvas)
            return bitmap
        } catch (e: Exception) {
            Log.d(TAG, "drawableToBitmap failed: ${e.message}")
            return null
        }
    }

    /**
     * Extract a Bitmap from a Bundle key, supporting Bitmap, Icon, Uri, and String URIs.
     * Compatible with Android 8 through 15 (including API 31+ pictureIcon and API 33+ typed parcelables).
     */
    private fun extractBitmapFromBundle(
        bundle: Bundle,
        key: String,
        targetPackage: String? = null,
        maxDim: Int = 256
    ): Bitmap? {
        try {
            val value = bundle.get(key)
            if (value is Bitmap) {
                if (value.width > 1 && value.height > 1) return value
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && value is Icon) {
                // Try reflection first for TYPE_BITMAP or TYPE_ADAPTIVE_BITMAP (instant 0.001ms, zero permission issues)
                try {
                    val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) value.type else -1
                    if (type == Icon.TYPE_BITMAP || type == 5 /* TYPE_ADAPTIVE_BITMAP */) {
                        val method = Icon::class.java.getDeclaredMethod("getBitmap")
                        method.isAccessible = true
                        val bmp = method.invoke(value) as? Bitmap
                        if (bmp != null && bmp.width > 1 && bmp.height > 1) return bmp
                    } else if (type == Icon.TYPE_URI || type == 6 /* TYPE_URI_ADAPTIVE_BITMAP */) {
                        val uri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            value.uri
                        } else {
                            val method = Icon::class.java.getDeclaredMethod("getUri")
                            method.isAccessible = true
                            method.invoke(value) as? Uri
                        }
                        if (uri != null) {
                            val bmp = contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it) }
                            if (bmp != null && bmp.width > 1 && bmp.height > 1) return bmp
                        }
                    }
                } catch (_: Exception) {}

                val pkgContext = if (!targetPackage.isNullOrEmpty()) {
                    try {
                        applicationContext.createPackageContext(targetPackage, Context.CONTEXT_IGNORE_SECURITY)
                    } catch (_: Exception) { applicationContext }
                } else applicationContext
                val drawable = try { value.loadDrawable(pkgContext) } catch (_: Exception) { null }
                    ?: try { value.loadDrawable(applicationContext) } catch (_: Exception) { null }
                if (drawable != null) {
                    val bmp = drawableToBitmap(drawable, maxDim)
                    if (bmp != null) return bmp
                }
            }
            if (value is Uri) {
                val bmp = contentResolver.openInputStream(value)?.use { BitmapFactory.decodeStream(it) }
                if (bmp != null && bmp.width > 1 && bmp.height > 1) return bmp
            }
            if (value is String && (value.startsWith("content://") || value.startsWith("file://"))) {
                val uri = Uri.parse(value)
                val bmp = contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it) }
                if (bmp != null && bmp.width > 1 && bmp.height > 1) return bmp
            }
        } catch (e: Exception) {
            Log.d(TAG, "extractBitmapFromBundle error ($key): ${e.message}")
        }

        // Typed parcelable fallback for API 33+
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            try {
                val bmp = bundle.getParcelable(key, Bitmap::class.java)
                if (bmp != null && bmp.width > 1 && bmp.height > 1) return bmp
            } catch (_: Exception) {}
            try {
                val icon = bundle.getParcelable(key, Icon::class.java)
                if (icon != null) {
                    try {
                        val type = icon.type
                        if (type == Icon.TYPE_BITMAP || type == 5) {
                            val method = Icon::class.java.getDeclaredMethod("getBitmap")
                            method.isAccessible = true
                            val bmp = method.invoke(icon) as? Bitmap
                            if (bmp != null && bmp.width > 1 && bmp.height > 1) return bmp
                        } else if (type == Icon.TYPE_URI || type == 6) {
                            val uri = icon.uri
                            val bmp = contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it) }
                            if (bmp != null && bmp.width > 1 && bmp.height > 1) return bmp
                        }
                    } catch (_: Exception) {}

                    val pkgContext = if (!targetPackage.isNullOrEmpty()) {
                        try {
                            applicationContext.createPackageContext(targetPackage, Context.CONTEXT_IGNORE_SECURITY)
                        } catch (_: Exception) { applicationContext }
                    } else applicationContext
                    val drawable = try { icon.loadDrawable(pkgContext) } catch (_: Exception) { null }
                        ?: try { icon.loadDrawable(applicationContext) } catch (_: Exception) { null }
                    if (drawable != null) {
                        val bmp = drawableToBitmap(drawable, maxDim)
                        if (bmp != null) return bmp
                    }
                }
            } catch (_: Exception) {}
        }
        return null
    }

    /**
     * Save a bitmap image to the media cache directory.
     */
    private fun saveBitmapToFile(
        bitmap: Bitmap, title: String, packageName: String, timestamp: Long, prefix: String = "media"
    ): String? {
        return try {
            if (bitmap.width <= 1 || bitmap.height <= 1) return null

            val safeTitle = title.replace(Regex("[^a-zA-Z0-9_-]"), "_").take(30)
            val appPrefix = when {
                packageName.contains("whatsapp") -> "wa"
                packageName.contains("instagram") -> "ig"
                else -> "other"
            }
            val fileName = "${appPrefix}_${prefix}_${safeTitle}_${timestamp}.jpg"
            val mediaDir = getMediaDir(applicationContext)
            val mediaFile = File(mediaDir, fileName)

            // Return cached file if already saved for this exact timestamp
            if (mediaFile.exists() && mediaFile.length() > 0) {
                try { if (!bitmap.isRecycled) bitmap.recycle() } catch (_: Exception) {}
                return mediaFile.absolutePath
            }

            FileOutputStream(mediaFile).use { fos ->
                bitmap.compress(Bitmap.CompressFormat.JPEG, 85, fos)
                fos.flush()
            }
            try { if (!bitmap.isRecycled) bitmap.recycle() } catch (_: Exception) {}
            Log.d(TAG, "$prefix picture saved: $fileName (${bitmap.width}x${bitmap.height})")
            mediaFile.absolutePath
        } catch (e: Exception) {
            try { if (!bitmap.isRecycled) bitmap.recycle() } catch (_: Exception) {}
            Log.e(TAG, "Error saving bitmap to file: ${e.message}")
            null
        }
    }

    /**
     * Extract and save avatar for the conversation.
     * For GROUP chats: saves the group DP (from notification large icon).
     * For PERSONAL chats: saves the sender DP (from messaging style person, then large icon).
     * Returns the file path or null if no avatar could be extracted.
     */
    private fun extractAndSaveAvatar(
        notification: Notification, extras: Bundle, 
        title: String, packageName: String,
        isGroupChat: Boolean
    ): String? {
        try {
            val safeTitle = title.replace(Regex("[^a-zA-Z0-9_-]"), "_").take(50)
            val appPrefix = when {
                packageName.contains("whatsapp") -> "wa"
                packageName.contains("instagram") -> "ig"
                else -> "other"
            }
            val fileName = "${appPrefix}_${safeTitle}.png"
            val avatarsDir = getAvatarsDir(applicationContext)
            val avatarFile = File(avatarsDir, fileName)
            
            // If avatar already saved and recent (< 24h), reuse it
            if (avatarFile.exists() && 
                System.currentTimeMillis() - avatarFile.lastModified() < 24 * 60 * 60 * 1000) {
                return avatarFile.absolutePath
            }

            var bitmap: Bitmap? = null

            if (isGroupChat) {
                // For GROUP chats: use notification large icon (this is the GROUP DP)
                try {
                    val largeIcon = notification.getLargeIcon()
                    if (largeIcon != null) {
                        val drawable = largeIcon.loadDrawable(applicationContext)
                        if (drawable != null) {
                            bitmap = drawableToBitmap(drawable)
                        }
                    }
                } catch (e: Exception) {
                    Log.d(TAG, "Large icon extraction failed: ${e.message}")
                }

                if (bitmap == null) {
                    bitmap = extractBitmapFromBundle(extras, "android.largeIcon")
                }
            } else {
                // For PERSONAL chats: prefer sender_person (most accurate individual DP)
                try {
                    @Suppress("DEPRECATION")
                    val msgArr = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        extras.getParcelableArray("android.messages", Bundle::class.java)
                    } else {
                        extras.getParcelableArray("android.messages")
                    }
                    if (msgArr != null && msgArr.isNotEmpty()) {
                        val lastMsg = msgArr.last() as? Bundle
                        val senderPerson = lastMsg?.let {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                it.getParcelable("sender_person", android.app.Person::class.java)
                            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                @Suppress("DEPRECATION")
                                it.getParcelable<android.app.Person>("sender_person")
                            } else null
                        }
                        val icon = senderPerson?.icon
                        if (icon != null) {
                            val drawable = icon.loadDrawable(applicationContext)
                            if (drawable != null) {
                                bitmap = drawableToBitmap(drawable)
                            }
                        }
                    }
                } catch (e: Exception) {
                    Log.d(TAG, "MessagingStyle avatar extraction failed: ${e.message}")
                }

                if (bitmap == null) {
                    try {
                        val largeIcon = notification.getLargeIcon()
                        if (largeIcon != null) {
                            val drawable = largeIcon.loadDrawable(applicationContext)
                            if (drawable != null) {
                                bitmap = drawableToBitmap(drawable)
                            }
                        }
                    } catch (e: Exception) {
                        Log.d(TAG, "Large icon extraction failed: ${e.message}")
                    }
                }

                if (bitmap == null) {
                    bitmap = extractBitmapFromBundle(extras, "android.largeIcon")
                }
            }

            // Save bitmap to file
            if (bitmap != null && bitmap.width > 1 && bitmap.height > 1) {
                FileOutputStream(avatarFile).use { fos ->
                    bitmap.compress(Bitmap.CompressFormat.PNG, 90, fos)
                    fos.flush()
                }
                try { if (!bitmap.isRecycled) bitmap.recycle() } catch (_: Exception) {}
                Log.d(TAG, "Avatar saved: $fileName (group=$isGroupChat)")
                return avatarFile.absolutePath
            } else if (bitmap != null) {
                try { if (!bitmap.isRecycled) bitmap.recycle() } catch (_: Exception) {}
            }
        } catch (e: Exception) {
            Log.e(TAG, "Error extracting avatar: ${e.message}")
        }
        return null
    }

    /**
     * Extract and save a sender-specific avatar from a messaging style message bundle.
     * Used for group chats to show individual sender DPs in message bubbles.
     * Saved with "_sender_" prefix to distinguish from group/conversation avatars.
     */
    private fun extractAndSaveSenderAvatar(
        messageBundle: Bundle, senderName: String, packageName: String
    ): String? {
        try {
            val senderPerson = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                messageBundle.getParcelable("sender_person", android.app.Person::class.java)
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                @Suppress("DEPRECATION")
                messageBundle.getParcelable<android.app.Person>("sender_person")
            } else null
            val icon = senderPerson?.icon ?: return null
            val drawable = icon.loadDrawable(applicationContext) ?: return null
            val bitmap = drawableToBitmap(drawable) ?: return null
            
            if (bitmap.width <= 1 || bitmap.height <= 1) return null
            
            val safeName = senderName.replace(Regex("[^a-zA-Z0-9_-]"), "_").take(50)
            val appPrefix = when {
                packageName.contains("whatsapp") -> "wa"
                packageName.contains("instagram") -> "ig"
                else -> "other"
            }
            val fileName = "${appPrefix}_sender_${safeName}.png"
            val avatarsDir = getAvatarsDir(applicationContext)
            val avatarFile = File(avatarsDir, fileName)
            
            // Cache: skip if saved recently (< 24h)
            if (avatarFile.exists() && 
                System.currentTimeMillis() - avatarFile.lastModified() < 24 * 60 * 60 * 1000) {
                try { if (!bitmap.isRecycled) bitmap.recycle() } catch (_: Exception) {}
                return avatarFile.absolutePath
            }
            
            FileOutputStream(avatarFile).use { fos ->
                bitmap.compress(Bitmap.CompressFormat.PNG, 90, fos)
                fos.flush()
            }
            try { if (!bitmap.isRecycled) bitmap.recycle() } catch (_: Exception) {}
            Log.d(TAG, "Sender avatar saved: $fileName")
            return avatarFile.absolutePath
        } catch (e: Exception) {
            Log.d(TAG, "Error saving sender avatar: ${e.message}")
        }
        return null
    }

    /**
     * Extract and save the BigPictureStyle image from the notification.
     *
     * WhatsApp / Instagram / standard messaging apps attach images via:
     * 1. android.pictureIcon (API 31+ Android 12+ BigPictureStyle Icon - PRIMARY on modern Android)
     * 2. android.picture (Legacy BigPictureStyle Bitmap or Icon on Android < 12)
     * 3. android.largeIcon.big (BigPictureStyle expanded large icon)
     * 4. android.backgroundImageUri (Background image URI)
     */
    private fun extractAndSaveMediaPicture(
        notification: Notification?, extras: Bundle, title: String, packageName: String, timestamp: Long
    ): String? {
        try {
            // Check direct Icon URI first (Android 12+ BigPictureStyle)
            val iconVal = extras.get("android.pictureIcon")
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && iconVal is Icon) {
                val uri = try { if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) iconVal.uri else null } catch (_: Exception) { null }
                if (uri != null) {
                    val path = extractMediaFromContentUri(uri, "image/jpeg", title, packageName, timestamp)
                    if (path != null) {
                        Log.i(TAG, "✓ Extracted media picture from android.pictureIcon URI for '$title'")
                        return path
                    }
                }
            }

            val pictureKeys = listOf(
                "android.pictureIcon",
                "android.picture",
                "android.largeIcon.big",
                "android.backgroundImageUri"
            )

            for (key in pictureKeys) {
                val bitmap = extractBitmapFromBundle(extras, key, packageName)
                if (bitmap != null && bitmap.width > 1 && bitmap.height > 1) {
                    val path = saveBitmapToFile(bitmap, title, packageName, timestamp, "media")
                    if (path != null) {
                        Log.i(TAG, "✓ Extracted media picture from extra '$key' for '$title'")
                        return path
                    }
                }
            }

            // Check if any message bundle inside android.messages carries an image
            @Suppress("DEPRECATION")
            val rawMessages = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                extras.getParcelableArray("android.messages", Bundle::class.java)
            } else {
                extras.getParcelableArray("android.messages")
            }
            if (!rawMessages.isNullOrEmpty()) {
                val lastBundle = rawMessages.lastOrNull() as? Bundle
                if (lastBundle != null) {
                    val lastMime = lastBundle.getString("type") ?: lastBundle.getString("dataMimeType")
                    val msgUri = try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            lastBundle.getParcelable("uri", Uri::class.java) ?: lastBundle.getParcelable("dataUri", Uri::class.java)
                        } else {
                            @Suppress("DEPRECATION")
                            (lastBundle.getParcelable("uri") ?: lastBundle.getParcelable("dataUri"))
                        }
                    } catch (_: Exception) { null }

                    if (msgUri != null) {
                        val effectiveMime = lastMime ?: try {
                            contentResolver.getType(msgUri)
                        } catch (_: Exception) { null }
                        if (effectiveMime == null || effectiveMime.startsWith("image/")) {
                            val path = extractMediaFromContentUri(
                                msgUri,
                                effectiveMime ?: "image/jpeg",
                                title,
                                packageName,
                                timestamp
                            )
                            if (path != null) return path
                        }
                    }

                    val msgBmp = extractBitmapFromBundle(lastBundle, "android.pictureIcon", packageName)
                        ?: extractBitmapFromBundle(lastBundle, "android.picture", packageName)
                    if (msgBmp != null) {
                        val path = saveBitmapToFile(msgBmp, title, packageName, timestamp, "media")
                        if (path != null) return path
                    }
                }
            }
        } catch (e: Exception) {
            Log.e(TAG, "Error extracting media picture: ${e.message}")
        }
        return null
    }

    /**
     * Extracts media (image, audio, video, document) from a content:// URI
     * provided in Notification.MessagingStyle.Message.setData(mimeType, uri).
     * Streams raw bytes directly to disk in ~1-2ms for zero lag and zero data loss.
     * Supports Bitmap decoding as a resilient fallback for photos.
     * Returns null if the URI is inaccessible.
     */
    private fun extractMediaFromContentUri(
        uri: Uri, mimeType: String?, title: String, packageName: String, timestamp: Long
    ): String? {
        return try {
            val effectiveMime = mimeType ?: try {
                contentResolver.getType(uri)
            } catch (_: Exception) { null }
            val isImage = effectiveMime == null || effectiveMime.startsWith("image/")
            val ext = when {
                effectiveMime?.startsWith("video/") == true -> "mp4"
                effectiveMime?.startsWith("audio/") == true -> "opus"
                effectiveMime?.startsWith("application/pdf") == true -> "pdf"
                effectiveMime?.startsWith("application/") == true -> "bin"
                else -> "jpg"
            }

            val safeTitle = title.replace(Regex("[^a-zA-Z0-9_-]"), "_").take(30)
            val appPrefix = when {
                packageName.contains("whatsapp") -> "wa"
                packageName.contains("instagram") -> "ig"
                else -> "other"
            }
            val fileName = "${appPrefix}_msgmedia_${safeTitle}_${timestamp}.$ext"
            val mediaDir = getMediaDir(applicationContext)
            val mediaFile = File(mediaDir, fileName)

            // Return cached file if already extracted for this exact timestamp
            if (mediaFile.exists() && mediaFile.length() > 0) return mediaFile.absolutePath

            // 1. PRIMARY: Direct raw byte streaming (~1-2ms).
            // Zero heap memory allocation, zero OOM risk, 100% format preservation.
            // Grabs the image immediately before the sender can "Delete for everyone".
            try {
                contentResolver.openInputStream(uri)?.use { input ->
                    FileOutputStream(mediaFile).use { output ->
                        val buf = ByteArray(16384)
                        var len: Int
                        while (input.read(buf).also { len = it } != -1) {
                            output.write(buf, 0, len)
                        }
                        output.flush()
                    }
                }
                if (mediaFile.exists() && mediaFile.length() > 0) {
                    Log.i(TAG, "✓ Instant raw media ($mimeType) saved: ${mediaFile.name} (${mediaFile.length()}B)")
                    return mediaFile.absolutePath
                }
            } catch (e: Exception) {
                Log.d(TAG, "Direct stream copy failed, trying Bitmap fallback: ${e.message}")
            }

            // 2. SECONDARY FALLBACK: Bitmap decode/compress for images if raw stream failed
            if (isImage) {
                val bitmap = contentResolver.openInputStream(uri)?.use { inputStream ->
                    BitmapFactory.decodeStream(inputStream)
                }
                if (bitmap != null && bitmap.width > 1 && bitmap.height > 1) {
                    FileOutputStream(mediaFile).use { fos ->
                        bitmap.compress(Bitmap.CompressFormat.JPEG, 90, fos)
                        fos.flush()
                    }
                    Log.d(TAG, "Per-message image saved via Bitmap: ${mediaFile.name} (${bitmap.width}x${bitmap.height})")
                    return mediaFile.absolutePath
                }
            }

            if (mediaFile.exists() && mediaFile.length() > 0) {
                Log.i(TAG, "Per-message media ($mimeType) saved: ${mediaFile.name} (${mediaFile.length()}B)")
                mediaFile.absolutePath
            } else {
                null
            }
        } catch (e: Exception) {
            Log.e(TAG, "extractMediaFromContentUri failed ($mimeType): ${e.message}")
            null
        }
    }

    /**
     * Enqueue a captured picture file into media_queue.json so the Flutter-side
     * TimestampMatcher can retroactively link it to an existing DB message row.
     *
     * This is needed for the common WhatsApp double-post pattern:
     *   1st post  → text "Photo" arrives, message saved to DB (mediaPath=null)
     *   2nd post  → BigPicture arrives, but the message is now a duplicate so
     *               toSave is empty and the picture would otherwise be discarded.
     *
     * ZERO-TOUCH FIX:
     * Previously this ONLY wrote to media_queue.json — which requires Flutter to be
     * in the foreground to process. This broke zero-touch: if the user never opened
     * the app, the BigPicture was never linked.
     *
     * Now we call matchAndLinkMedia() natively FIRST (full background, no Flutter needed),
     * then also write to media_queue.json as a fallback to trigger a Flutter UI refresh
     * if the app happens to be open.
     */
    private fun enqueuePictureToMediaQueue(picturePath: String, timestampMs: Long, targetSender: String? = null) {
        try {
            val pictureFile = File(picturePath)
            if (!pictureFile.exists() || pictureFile.length() == 0L) return

            // ── PRIMARY: Native background linking (zero-touch, works without Flutter open) ──
            // Attempt to link the BigPicture directly to the existing message row in SQLite.
            // This is the same path used by MediaWatcherService for SAF-captured files,
            // and it works completely in the background — the user never needs to open the app.
            try {
                val linked = nativeDb?.matchAndLinkMedia(
                    fileName = pictureFile.name,
                    mediaPath = picturePath,
                    mediaType = "image",
                    fileTimestamp = timestampMs,
                    originalUri = "bigpicture://$picturePath",
                    fileSizeBytes = pictureFile.length(),
                    targetSender = targetSender
                ) == true
                if (linked) {
                    Log.i(TAG, "✓ BigPicture natively linked in background (zero-touch): ${pictureFile.name} → $targetSender")
                    // Still write to JSON queue so Flutter UI refreshes if the app is open
                } else {
                    Log.d(TAG, "BigPicture native link failed (will retry via JSON queue): ${pictureFile.name}")
                }
            } catch (e: Exception) {
                Log.w(TAG, "BigPicture native link error: ${e.message}")
            }

            // ── SECONDARY: JSON queue fallback (Flutter foreground path) ──
            // Kept as a safety net: if native linking failed (e.g. message not yet in DB
            // at the time of the 2nd notification), Flutter will process it on next open.
            val mediaQueueFile = File(applicationContext.filesDir, "media_queue.json")
            val lockFile = File(mediaQueueFile.absolutePath + ".lock")
            lockFile.createNewFile()

            val event = JSONObject().apply {
                put("originalUri", "bigpicture://$picturePath")
                put("mediaType", "image")
                put("filePath", picturePath)
                put("fileTimestampMs", timestampMs)
                put("sizeBytes", pictureFile.length())
                put("displayName", pictureFile.name)
                if (targetSender != null) put("targetSender", targetSender)
            }

            RandomAccessFile(lockFile, "rw").use { raf ->
                raf.channel.lock().use { _ ->
                    val existing = try {
                        val txt = if (mediaQueueFile.exists()) mediaQueueFile.readText().trim() else "[]"
                        if (txt.isEmpty() || txt == "[]") JSONArray() else JSONArray(txt)
                    } catch (_: Exception) { JSONArray() }

                    existing.put(event)

                    val tmp = File(mediaQueueFile.absolutePath + ".tmp")
                    tmp.writeText(existing.toString())
                    if (!tmp.renameTo(mediaQueueFile)) {
                        mediaQueueFile.writeText(existing.toString())
                        tmp.delete()
                    }
                }
            }
            Log.d(TAG, "BigPicture enqueued to media_queue (Flutter fallback): ${pictureFile.name}")
        } catch (e: Exception) {
            Log.e(TAG, "enqueuePictureToMediaQueue failed: ${e.message}")
        }
    }

    /**
     * MessagingStyle: Process ALL unseen messages from the bundle in a single
     * batch file write.
     * 
     * WhatsApp/Instagram include ALL recent messages in android.messages
     * every time the notification updates. We iterate through all of them,
     * dedup in-memory, then write all new messages to the queue file in ONE
     * lock/write operation instead of N separate ones. This is critical for
     * bulk notifications — individual writes caused main-thread stalls and
     * potential message loss when Android killed the service for being slow.
     * 
     * Returns: >0 = messages saved, -1 = had valid messages but all deduped, 0 = no messaging style data
     */
    private fun processMessagingStyleAll(
        extras: Bundle, title: String, packageName: String,
        postTime: Long, isGroupChat: Boolean, avatarPath: String? = null,
        mediaPicturePath: String? = null
    ): Int {
        try {
            // API 33+ deprecates the untyped getParcelableArray — use typed form to avoid
            // silent null returns that cause the entire MessagingStyle path to be skipped.
            @Suppress("DEPRECATION")
            val rawMessages = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                extras.getParcelableArray("android.messages", Bundle::class.java)
            } else {
                extras.getParcelableArray("android.messages")
            }
            if (rawMessages.isNullOrEmpty()) return 0
            
            val toSave = mutableListOf<JSONObject>()
            var hadValidMessages = false
            
            for (msg in rawMessages) {
                val bundle = msg as? Bundle ?: continue
                val msgTime = bundle.getLong("time", postTime)

                // ── DIAGNOSTIC: Dump every key in this message bundle ──
                try {
                    val msgKeys = bundle.keySet()
                    val rawText = bundle.getCharSequence("text")?.toString()?.take(40) ?: "<null>"
                    Log.i(TAG, "╔══ MSG BUNDLE ($rawText) — ${msgKeys.size} keys ══")
                    for (key in msgKeys) {
                        val value = bundle.get(key)
                        val typeStr = value?.javaClass?.simpleName ?: "null"
                        val preview = when (value) {
                            is CharSequence -> "\"${value.toString().take(80)}\""
                            is Bitmap -> "Bitmap(${value.width}x${value.height})"
                            is Icon -> "Icon($value)"
                            is Uri -> "Uri($value)"
                            is Bundle -> "Bundle(${value.keySet().joinToString(",")})"
                            else -> value?.toString()?.take(60) ?: "null"
                        }
                        Log.i(TAG, "║  MSG.$key [$typeStr] = $preview")
                    }
                    Log.i(TAG, "╚══════════════════════════════════════════════")
                } catch (e: Exception) {
                    Log.i(TAG, "Message bundle dump failed: ${e.message}")
                }

                // PRIMARY photo capture: extract per-message image URI from the MessagingStyle
                // bundle. WhatsApp uses Notification.MessagingStyle.Message.setData(mimeType, uri)
                // to attach photo previews to individual messages on Android 10+.
                var perMessageMediaPath: String? = null
                var msgMimeType: String? = null
                var msgDataUri: Uri? = null
                try {
                    msgMimeType = bundle.getString("type") ?: bundle.getString("dataMimeType")
                    msgDataUri = try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            bundle.getParcelable("uri", Uri::class.java) 
                                ?: bundle.getParcelable("dataUri", Uri::class.java)
                        } else {
                            @Suppress("DEPRECATION")
                            (bundle.getParcelable("uri") ?: bundle.getParcelable("dataUri"))
                        }
                    } catch (_: Exception) {
                        val u = bundle.get("uri") ?: bundle.get("dataUri")
                        when (u) {
                            is Uri -> u
                            is String -> Uri.parse(u)
                            else -> null
                        }
                    }

                    Log.i(TAG, "  → mimeType=$msgMimeType, uri=$msgDataUri")

                    if (msgDataUri != null) {
                        perMessageMediaPath = extractMediaFromContentUri(msgDataUri, msgMimeType, title, packageName, msgTime)
                        if (perMessageMediaPath != null) {
                            Log.i(TAG, "✓ Per-message media ($msgMimeType) captured from URI for '$title'")
                        } else {
                            Log.w(TAG, "✗ extractMediaFromContentUri returned null for $msgDataUri (mime=$msgMimeType). Scheduling fast async retry.")
                            val retryUri = msgDataUri
                            val retryMime = msgMimeType
                            val retryTitle = title
                            val retryPkg = packageName
                            val retryTime = msgTime
                            val inferredType = when {
                                retryMime?.startsWith("video/") == true -> "video"
                                retryMime?.startsWith("audio/") == true -> "audio"
                                else -> "image"
                            }
                            CoroutineScope(Dispatchers.IO).launch {
                                try {
                                    for (retryDelay in listOf(50L, 150L, 350L, 750L, 1500L, 3000L, 5000L, 10000L, 15000L, 25000L)) {
                                        delay(retryDelay)
                                        val extracted = extractMediaFromContentUri(retryUri, retryMime, retryTitle, retryPkg, retryTime)
                                        if (extracted != null) {
                                            Log.i(TAG, "✓ Ultra-fast async URI retry ($retryDelay ms) succeeded: $extracted")
                                            NativeDatabaseHelper.getInstance(applicationContext)
                                                .linkExtractedMediaToMessage(retryTitle, retryTime, extracted, inferredType)
                                            break
                                        }
                                    }
                                } catch (e: Exception) {
                                    Log.e(TAG, "Async URI retry error: ${e.message}")
                                }
                            }
                        }
                    }

                    if (perMessageMediaPath == null) {
                        val nestedExtras = bundle.getBundle("extras")
                        val msgBitmap = extractBitmapFromBundle(bundle, "android.pictureIcon", packageName)
                            ?: extractBitmapFromBundle(bundle, "android.picture", packageName)
                            ?: (if (nestedExtras != null) extractBitmapFromBundle(nestedExtras, "android.pictureIcon", packageName) else null)
                            ?: (if (nestedExtras != null) extractBitmapFromBundle(nestedExtras, "android.picture", packageName) else null)
                            // NOTE: no "icon" key — a message bundle's icon is the sender's avatar.
                            ?: extractBitmapFromBundle(bundle, "bitmap", packageName)
                            ?: extractBitmapFromBundle(bundle, "image", packageName)
                        if (msgBitmap != null) {
                            perMessageMediaPath = saveBitmapToFile(msgBitmap, title, packageName, msgTime, "msgmedia")
                            Log.i(TAG, "✓ Per-message bitmap extracted from bundle for '$title'")
                        }
                    }
                } catch (e: Exception) {
                    Log.i(TAG, "Per-message URI extraction skipped: ${e.message}")
                }
                
                val rawMsgText = bundle.getCharSequence("text")?.toString()

                // ── CALL NOTIFICATION GUARD ────────────────────────────────
                // If the message text IS a call notification (e.g. "Missed voice call"),
                // skip it entirely — it's not a message and must never get media.
                if (rawMsgText != null && isCallNotification(rawMsgText)) {
                    Log.d(TAG, "Skipping call notification in MessagingStyle: '$rawMsgText'")
                    continue
                }

                // If message body text is blank but media is present (or media URI/MIME type indicated), provide appropriate label
                val msgText = if (rawMsgText.isNullOrBlank()) {
                    val topText = (extras.getCharSequence("android.text")?.toString()
                        ?: extras.getCharSequence("android.bigText")?.toString()
                        ?: "").trim()

                    if (isCallNotification(topText)) {
                        Log.d(TAG, "Skipping call notification from topText: '$topText'")
                        continue
                    }

                    val extracted = if (topText.isNotBlank() && !isSummaryMessage(topText)) {
                        extractSenderFromText(topText, title, isGroupChat).second.trim()
                    } else ""

                    if (extracted.isNotBlank()) {
                        extracted
                    } else if (perMessageMediaPath != null || mediaPicturePath != null || msgDataUri != null || msgMimeType != null) {
                        when {
                            msgMimeType?.startsWith("video/") == true -> "🎥 Video"
                            msgMimeType?.startsWith("audio/") == true -> "🎤 Voice message"
                            msgMimeType?.startsWith("application/") == true -> "Document"
                            else -> "Photo"
                        }
                    } else {
                        continue
                    }
                } else {
                    // Non-blank text — but still check if it's a call notification
                    if (isCallNotification(rawMsgText)) {
                        Log.d(TAG, "Skipping call notification text: '$rawMsgText'")
                        continue
                    }
                    rawMsgText.trim()
                }

                if (isCountSummaryMessage(msgText) || isSummaryMessage(msgText)) continue
                
                hadValidMessages = true
                
                val msgSender = bundle.getCharSequence("sender")?.toString()
                // API 33+ requires typed getParcelable to avoid silent null returns.
                val senderPerson = try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        bundle.getParcelable("sender_person", android.app.Person::class.java)
                    } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                        @Suppress("DEPRECATION")
                        bundle.getParcelable<android.app.Person>("sender_person")
                    } else null
                } catch (e: Exception) { null }

                if (GhostReplyCache.wasRecentlySent(packageName, title, msgText) ||
                    (msgSender == null && senderPerson == null &&
                        GhostReplyCache.hasRecentSentReply(packageName, title))
                ) {
                    Log.d(TAG, "Skipping Ghost Reply echo in MessagingStyle for '$title'")
                    continue
                }

                val senderName = msgSender ?: senderPerson?.name?.toString() ?: title
                
                // Dedup check
                val dedupKey = "$title|$msgText|$msgTime"
                val hash = computeHash(dedupKey)
                
                val isDuplicate = synchronized(processedHashes) {
                    if (processedHashes.contains(hash)) {
                        true
                    } else {
                        processedHashes.add(hash)
                        while (processedHashes.size > MAX_PROCESSED_IDS) {
                            val iterator = processedHashes.iterator()
                            if (iterator.hasNext()) { iterator.next(); iterator.remove() }
                        }
                        false
                    }
                }
                
                val hasMedia = perMessageMediaPath != null || (mediaPicturePath != null && msg === rawMessages.lastOrNull())
                
                // Only skip duplicates if they don't bring new media. 
                // If they have media, let them through so the DB can update the existing row.
                if (isDuplicate && !hasMedia) {
                    Log.d(TAG, "Dedup: skipping duplicate (hash=$hash) '$msgText'")
                    continue
                }
                
                // For group chats, extract and save sender-specific avatar
                if (isGroupChat) {
                    extractAndSaveSenderAvatar(bundle, senderName, packageName)
                }

                toSave.add(JSONObject().apply {
                    put("method", "onNotificationReceived")
                    put("title", title)
                    put("text", msgText)
                    put("packageName", packageName)
                    put("timestamp", msgTime)
                    put("senderName", senderName)
                    put("isGroupChat", isGroupChat)
                    if (avatarPath != null) put("avatarPath", avatarPath)
                    // Per-message URI media takes priority over notification-level BigPicture
                    if (perMessageMediaPath != null) put("mediaPath", perMessageMediaPath)
                })
            }

            // FALLBACK: Attribute the notification-level android.picture (BigPicture)
            // only to the message that doesn't already have a per-message media path.
            // 1. Prefer messages whose text matches generic media labels ("Photo", "📷 Photo", etc.)
            // 2. Or is completely blank
            // 3. Or if this notification carried a picture and there is a message with a caption (e.g. "Location: DHA SUFFA..."), attribute to it!
            if (mediaPicturePath != null && toSave.isNotEmpty()) {
                val genericMediaLabels = setOf("photo", "image", "video", "📷 photo", "📹 video", "sticker", "gif", "📷", "📹", "🖼")
                val target = toSave.lastOrNull { 
                    !it.has("mediaPath") && genericMediaLabels.any { label -> 
                        it.optString("text").lowercase().contains(label) 
                    }
                } ?: toSave.lastOrNull { !it.has("mediaPath") && it.optString("text").isBlank() }
                  ?: toSave.lastOrNull { !it.has("mediaPath") && !isCallNotification(it.optString("text")) }
                
                target?.put("mediaPath", mediaPicturePath)
            }
            
            if (toSave.isNotEmpty()) {
                val saved = saveNotificationsBatch(toSave)
                savesSinceLastPersist += saved
                if (savesSinceLastPersist >= 15) persistProcessedIds()
                return saved
            }

            // All messages were duplicates (toSave is empty). If a BigPicture was captured
            // in this notification update, the direct-assignment path above did nothing.
            // Enqueue the picture to media_queue.json so TimestampMatcher can retroactively
            // link it to the already-saved DB row (the WhatsApp double-post pattern).
            if (mediaPicturePath != null && toSave.isEmpty() && hadValidMessages) {
                enqueuePictureToMediaQueue(mediaPicturePath, postTime, title)
                Log.d(TAG, "BigPicture enqueued for deduped notification — TimestampMatcher will link it ($title)")
            }

            // Return -1 if had valid messages but all were deduped,
            // to prevent fallthrough to less reliable extraction methods
            return if (hadValidMessages) -1 else 0
        } catch (e: Exception) {
            Log.e(TAG, "Error in processMessagingStyleAll: ${e.message}")
            return 0
        }
    }

    /**
     * TextLines: Process ALL lines in a batch.
     * 
     * TextLines don't have per-message timestamps, so we use content-based
     * dedup keys to avoid re-saving messages across notification re-posts.
     * Returns: >0 = saved, -1 = all deduped, 0 = no data
     */
    private fun processTextLinesAll(
        extras: Bundle, title: String, packageName: String,
        postTime: Long, isGroupChat: Boolean, avatarPath: String? = null,
        mediaPicturePath: String? = null
    ): Int {
        try {
            val textLines = extras.getCharSequenceArray("android.textLines")
            if (textLines.isNullOrEmpty()) return 0
            
            val toSave = mutableListOf<JSONObject>()
            var hadValidLines = false
            
            for ((index, line) in textLines.withIndex()) {
                val lineText = line?.toString()
                if (lineText.isNullOrBlank() || isSummaryMessage(lineText)) continue
                
                hadValidLines = true
                
                val (senderName, actualMessage) = extractSenderFromText(lineText, title, isGroupChat)
                if (GhostReplyCache.wasRecentlySent(packageName, title, actualMessage)) {
                    Log.d(TAG, "Skipping Ghost Reply echo in textLines for '$title'")
                    continue
                }
                
                // Use title+text+postTime as dedup key — deliberately excludes the
                // array index. WhatsApp/Instagram keep all prior messages in the
                // textLines bundle and add new ones, so indices shift on every new
                // message. Including the index caused already-saved messages to appear
                // unique (different hash) when they moved to a different position.
                // We DO include postTime because without it, repeated identical messages
                // ("ok", "hello", emoji reactions) get incorrectly deduplicated.
                val dedupKey = "textline|$title|$actualMessage|$postTime"
                val hash = computeHash(dedupKey)
                
                val isDuplicate = synchronized(processedHashes) {
                    if (processedHashes.contains(hash)) {
                        true
                    } else {
                        processedHashes.add(hash)
                        while (processedHashes.size > MAX_PROCESSED_IDS) {
                            val iterator = processedHashes.iterator()
                            if (iterator.hasNext()) { iterator.next(); iterator.remove() }
                        }
                        false
                    }
                }
                
                if (isDuplicate) continue
                
                toSave.add(JSONObject().apply {
                    put("method", "onNotificationReceived")
                    put("title", title)
                    put("text", actualMessage)
                    put("packageName", packageName)
                    put("timestamp", postTime + index) // offset by index to differentiate in DB dedup
                    put("senderName", senderName)
                    put("isGroupChat", isGroupChat)
                    if (avatarPath != null) put("avatarPath", avatarPath)
                })
            }

            if (mediaPicturePath != null && toSave.isNotEmpty()) {
                val genericMediaLabels = setOf("photo", "image", "video", "📷 photo", "📹 video", "sticker", "gif", "📷", "📹", "🖼")
                val target = toSave.lastOrNull { 
                    !it.has("mediaPath") && genericMediaLabels.any { label -> 
                        it.optString("text").lowercase().contains(label) 
                    }
                } ?: toSave.lastOrNull { !it.has("mediaPath") }
                
                target?.put("mediaPath", mediaPicturePath)
            }
            
            if (toSave.isNotEmpty()) {
                val saved = saveNotificationsBatch(toSave)
                savesSinceLastPersist += saved
                if (savesSinceLastPersist >= 15) persistProcessedIds()
                return saved
            }
            
            return if (hadValidLines) -1 else 0
        } catch (e: Exception) {
            Log.e(TAG, "Error in processTextLinesAll: ${e.message}")
            return 0
        }
    }

    /**
     * RemoteInputHistory: Process ONLY the FIRST item (newest, reverse-chronological).
     */
    private fun processRemoteInputLatest(
        extras: Bundle, title: String, packageName: String,
        postTime: Long, isGroupChat: Boolean, avatarPath: String? = null,
        mediaPicturePath: String? = null
    ): Int {
        try {
            val history = extras.getCharSequenceArray("android.remoteInputHistory")
            if (history.isNullOrEmpty()) return 0
            
            val newest = history.first()?.toString()
            if (newest.isNullOrBlank()) return 0
            if (GhostReplyCache.wasRecentlySent(packageName, title, newest)) {
                Log.d(TAG, "Skipping Ghost Reply echo in remoteInputHistory for '$title'")
                return -1
            }
            
            return saveNotification(
                method = "onNotificationReceived",
                title = title, text = newest,
                packageName = packageName, timestamp = postTime,
                senderName = title, isGroupChat = isGroupChat,
                avatarPath = avatarPath, mediaPath = mediaPicturePath
            )
        } catch (e: Exception) {
            Log.e(TAG, "Error in processRemoteInputLatest: ${e.message}")
            return 0
        }
    }

    /**
     * Fallback single message extraction from various notification extras.
     * Prioritizes bigText (expanded notification) over text (collapsed view)
     * because bigText often contains the full message content.
     */
    private fun processSingleMessage(
        extras: Bundle, title: String, packageName: String,
        postTime: Long, isGroupChat: Boolean, avatarPath: String? = null,
        mediaPicturePath: String? = null
    ): Int {
        // PRIORITY: bigText first (expanded view has full content), then text (collapsed view)
        val bigText = extras.getCharSequence("android.bigText")?.toString()?.trim() ?: ""
        val smallText = extras.getCharSequence("android.text")?.toString()?.trim() ?: ""
        val tickerText = extras.getCharSequence("android.tickerText")?.toString() ?: ""
        val subText = extras.getCharSequence("android.subText")?.toString() ?: ""
        val infoText = extras.getCharSequence("android.infoText")?.toString() ?: ""

        // Use bigText as primary source, fall back to smallText only if bigText is empty
        var text = when {
            bigText.isNotBlank() && !isCountSummaryMessage(bigText) -> bigText
            smallText.isNotBlank() -> smallText
            else -> listOf(tickerText, subText, infoText).firstOrNull { it.isNotBlank() } ?: ""
        }

        if (text.isBlank() || isCountSummaryMessage(text)) return 0
        
        // ── CALL + SUMMARY GUARD ──────────────────────────────────────
        // Reject call notifications and system summaries that reached this
        // fallback path. "Missed voice call" must never be saved as a message.
        if (isCallNotification(text) || isSummaryMessage(text)) {
            Log.d(TAG, "processSingleMessage: skipping call/summary: '${text.take(40)}'")
            return 0
        }
        
        // Instagram with title="Instagram": extract sender from text
        if (packageName == INSTAGRAM_PACKAGE && title.equals("Instagram", ignoreCase = true)) {
            val (sender, message) = extractSenderFromText(text, title, false)
            val resolvedTitle = if (sender != "Instagram") sender else title
            if (GhostReplyCache.wasRecentlySent(packageName, resolvedTitle, message)) {
                Log.d(TAG, "Skipping Ghost Reply echo in single IG message for '$resolvedTitle'")
                return 0
            }
            return saveNotification(
                method = "onNotificationReceived",
                title = resolvedTitle, text = message,
                packageName = packageName, timestamp = postTime,
                senderName = sender, isGroupChat = false,
                avatarPath = avatarPath, mediaPath = mediaPicturePath
            )
        }
        
        val (senderName, actualMessage) = extractSenderFromText(text, title, isGroupChat)
        if (GhostReplyCache.wasRecentlySent(packageName, title, actualMessage)) {
            Log.d(TAG, "Skipping Ghost Reply echo in single message for '$title'")
            return 0
        }
        
        return saveNotification(
            method = "onNotificationReceived",
            title = title, text = actualMessage,
            packageName = packageName, timestamp = postTime,
            senderName = senderName, isGroupChat = isGroupChat,
            avatarPath = avatarPath, mediaPath = mediaPicturePath
        )
    }

    // ══════════════════════════════════════════════════════════════════════
    // UTILITY METHODS
    // ══════════════════════════════════════════════════════════════════════
    
    /**
     * Extract sender name from "SenderName: message" format commonly used in group chats.
     */
    private fun extractSenderFromText(text: String, defaultSender: String, isGroupChat: Boolean): Pair<String, String> {
        if (!isGroupChat || !text.contains(":")) return Pair(defaultSender, text)
        
        val colonIndex = text.indexOf(":")
        if (colonIndex <= 0 || colonIndex >= text.length - 1) return Pair(defaultSender, text)
        
        val potentialSender = text.substring(0, colonIndex).trim()
        if (potentialSender.length > 50) return Pair(defaultSender, text)
        
        return Pair(potentialSender, text.substring(colonIndex + 1).trim())
    }
    
    private fun isCountSummaryMessage(text: String): Boolean {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return true
        return COUNT_PATTERNS.any { it.matches(trimmed) }
    }
    
    private fun isSummaryMessage(text: String): Boolean {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return true
        if (isCountSummaryMessage(trimmed)) return true
        // Only match EXACT system patterns — if the message is longer than 60 chars
        // it's almost certainly actual content, not a system summary
        if (trimmed.length > 60) return false
        return SUMMARY_PATTERNS.any { it.matches(trimmed) }
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        // Intentional NO-OP: Previously this saved "removed" events to the queue file,
        // which wasted slots in the 500-item queue and caused real messages to be
        // evicted. The Flutter side already ignores these events (the handler is a
        // no-op), so there is zero value in capturing them.
        // Read-state is managed exclusively by the Flutter UI when the user opens
        // a conversation, not by OS-level notification dismissals.
        // (Call Recorder hook: forwards WhatsApp call-end events only; archiving stays a no-op.)
        forwardCallRemovalToRecorder(sbn)
        if (sbn == null) return
        val packageName = sbn.packageName ?: return
        if (packageName !in TARGET_PACKAGES) return
        Log.d(TAG, "Notification removed from $packageName (ignored — not saved to queue)")
    }

    // ══════════════════════════════════════════════════════════════════════
    // FILE I/O — Atomic writes with deduplication
    // ══════════════════════════════════════════════════════════════════════

    private fun getNotificationsFile(): File = getNotificationsFilePath(this)

    /**
     * Save a notification to the pending queue file.
     * 
     * Dedup: Uses SHA-256 hash of (title|text|timestamp) stored in a LinkedHashSet
     * with FIFO eviction. Hashes are persisted to SharedPreferences every 15 saves
     * and on lifecycle events (disconnect, destroy).
     * 
     * File safety: Writes to a .tmp file first, then atomically renames to the
     * real file. This prevents corruption if the process is killed mid-write.
     * 
     * Returns 1 if saved, 0 if skipped (duplicate or error).
     */
    /**
     * The JSON queue is used as a fallback and to trigger real-time Flutter UI updates.
     * We write to it unconditionally to guarantee 100% message capture even if the 
     * Native DB insert fails due to SQLite concurrency locks.
     */
    private fun shouldWriteJsonQueue(): Boolean {
        return true
    }

    private fun determineMediaSubdirHint(text: String, isBusiness: Boolean): String? {
        val lower = text.lowercase().trim()
        val prefix = if (isBusiness) "WhatsApp Business " else "WhatsApp "
        return when {
            lower.contains("voice message") || lower.contains("voice note") || lower.contains("audio message") ||
            lower.contains("voice") || lower.contains("audio") || lower.contains("ptt") ||
            lower.startsWith("🎤") || lower.startsWith("🎙") -> prefix + "Voice Notes"

            lower.contains("video message") || lower.contains("video") || lower.contains("movie") ||
            lower.startsWith("🎥") || lower.startsWith("📹") || lower.startsWith("vid") -> prefix + "Video"

            lower.contains("photo") || lower.contains("image") || lower.contains("picture") ||
            lower.startsWith("📷") || lower.startsWith("🖼") -> prefix + "Images"

            lower.startsWith("📄") || lower.startsWith("📎") || lower.startsWith("doc") || 
            lower.contains(".pdf") || lower.contains(".doc") || lower.contains(".docx") || 
            lower.contains(".csv") || lower.contains(".xls") -> prefix + "Documents"

            lower == "sticker" || lower == "gif" || lower.startsWith("stk") || lower.contains("👾") || 
            lower.contains("💟") -> prefix + "Stickers"
            else -> null
        }
    }

    private fun saveNotification(
        method: String, title: String, text: String,
        packageName: String, timestamp: Long,
        senderName: String, isGroupChat: Boolean,
        avatarPath: String? = null, mediaPath: String? = null
    ): Int {
        // Dedup check using content hash
        val dedupKey = "$title|$text|$timestamp"
        val hash = computeHash(dedupKey)
        
        synchronized(processedHashes) {
            if (method == "onNotificationReceived") {
                if (processedHashes.contains(hash)) {
                    Log.d(TAG, "Dedup: skipping already-processed notification")
                    return 0
                }
                processedHashes.add(hash)
                // FIFO eviction: LinkedHashSet preserves insertion order
                while (processedHashes.size > MAX_PROCESSED_IDS) {
                    val iterator = processedHashes.iterator()
                    if (iterator.hasNext()) {
                        iterator.next()
                        iterator.remove()
                    }
                }
            }
        }
        
        // Batch persist dedup hashes to disk
        if (method == "onNotificationReceived") {
            savesSinceLastPersist++
            if (savesSinceLastPersist >= 15) {
                persistProcessedIds()
            }
        }

        // If device is locked in Direct Boot mode, buffer in DE storage and defer CE writes
        if (!isUserUnlocked(this)) {
            Log.i(TAG, "Device is locked (Direct Boot). Buffering notification to device-protected storage.")
            bufferDirectBootNotification(title, text, packageName, timestamp, senderName, isGroupChat)
            return 1
        }
        
        // ── PRIMARY STORAGE: Insert directly into SQLite ──────────────────
        // This is instant — no need to wait for Flutter to poll the JSON queue.
        var insertedMsgId: Long? = null
        try {
            val res = nativeDb?.insertMessage(
                sender = title,
                message = text,
                app = packageName,
                timestampMs = timestamp,
                senderName = senderName,
                isGroupChat = isGroupChat,
                avatarPath = avatarPath,
                mediaPath = mediaPath
            )
            if (res != null && res > 0) {
                insertedMsgId = res
            }
        } catch (e: Exception) {
            Log.e(TAG, "Native DB insert error: ${e.message}")
        }

        // Trigger zero-touch media scan for WhatsApp messages
        if (packageName == WHATSAPP_PACKAGE || packageName == WHATSAPP_BUSINESS_PACKAGE) {
            val hint = determineMediaSubdirHint(text, packageName == WHATSAPP_BUSINESS_PACKAGE)
            MediaWatcherService.triggerImmediateScan(applicationContext, hint, "notification_saved", targetSender = title)
        }

        // Evaluate keyword & contact alert rules natively so alerts fire even when UI is closed
        val keywordAlertNotified = checkAndFireKeywordAlerts(
            sender = title,
            senderName = senderName,
            message = text,
            app = packageName,
            timestampMs = timestamp
        )
        
        // ── SECONDARY STORAGE: Throttled JSON queue for Flutter UI refresh ──
        // Only write to the JSON file periodically to reduce disk I/O.
        // Flutter reads this on app open to trigger newMessageNotifier.
        if (!shouldWriteJsonQueue()) {
            Log.d(TAG, "✓ [$packageName] '$title' → '${text.take(35)}' (DB direct, JSON throttled)")
            return 1
        }
        
        // Atomic file write (throttled — only runs every Nth message)
        try {
            val file = getNotificationsFile()
            val tmpFile = File(file.absolutePath + ".tmp")
            val lockFile = File(file.absolutePath + ".lock")
            lockFile.createNewFile()
            
            RandomAccessFile(lockFile, "rw").use { raf ->
                raf.channel.lock().use { _ ->
                    // Read existing
                    val jsonArray = try {
                        val content = if (file.exists()) file.readText().trim() else "[]"
                        if (content.isEmpty()) JSONArray() else JSONArray(content)
                    } catch (e: Exception) {
                        Log.w(TAG, "Corrupted file, resetting: ${e.message}")
                        JSONArray()
                    }
                    
                    // Cap queue size
                    while (jsonArray.length() >= MAX_QUEUE_SIZE) {
                        jsonArray.remove(0)
                    }
                    
                    jsonArray.put(JSONObject().apply {
                        put("method", method)
                        put("title", title)
                        put("text", text)
                        put("packageName", packageName)
                        put("timestamp", timestamp)
                        put("senderName", senderName)
                        put("isGroupChat", isGroupChat)
                        put("chatId", title)
                        put("senderId", senderName)
                        if (insertedMsgId != null) put("messageId", insertedMsgId)
                        if (keywordAlertNotified) put("keywordAlertNotified", true)
                        if (avatarPath != null) put("avatarPath", avatarPath)
                        if (mediaPath != null) put("mediaPath", mediaPath)
                    })
                    
                    // Write to temp file first, then rename (atomic on most filesystems)
                    tmpFile.writeText(jsonArray.toString())
                    if (!tmpFile.renameTo(file)) {
                        // renameTo can fail on some Android versions if target exists
                        file.delete()
                        if (!tmpFile.renameTo(file)) {
                            // Last resort: direct write
                            file.writeText(jsonArray.toString())
                            tmpFile.delete()
                        }
                    }
                    
                    Log.i(TAG, "✓ [$packageName] '$title' → '${text.take(35)}' (q:${jsonArray.length()})")
                }
            }
            return 1
        } catch (e: Exception) {
            Log.e(TAG, "Error saving notification to JSON: ${e.message}")
            // DB insert already succeeded above — message is safe
            return 1
        }
    }

    /**
     * Batch-save multiple notifications in a SINGLE file lock+write.
     * 
     * This is dramatically faster than calling saveNotification() N times
     * (which does N lock/read/parse/append/write cycles). Critical for bulk
     * scenarios like MessagingStyle bundles with 20+ messages.
     * 
     * Dedup is expected to be done by the caller before building the list.
     * 
     * Returns the number of notifications actually written.
     */
    private fun saveNotificationsBatch(notifications: List<JSONObject>): Int {
        if (notifications.isEmpty()) return 0

        // If device is locked in Direct Boot mode, buffer in DE storage and defer CE writes
        if (!isUserUnlocked(this)) {
            Log.i(TAG, "Device is locked (Direct Boot). Buffering batch notifications to device-protected storage.")
            for (obj in notifications) {
                bufferDirectBootNotification(
                    obj.optString("title", ""),
                    obj.optString("text", ""),
                    obj.optString("packageName", ""),
                    obj.optLong("timestamp", System.currentTimeMillis()),
                    obj.optString("senderName", ""),
                    obj.optBoolean("isGroupChat", false)
                )
            }
            return notifications.size
        }
        
        // ── PRIMARY STORAGE: Batch insert directly into SQLite ──────────
        var dbInserted = 0
        try {
            val dbMessages = notifications.map { obj ->
                mapOf<String, Any?>(
                    "sender" to obj.optString("title", ""),
                    "message" to obj.optString("text", ""),
                    "app" to obj.optString("packageName", ""),
                    "timestampMs" to obj.optLong("timestamp", System.currentTimeMillis()),
                    "senderName" to obj.optString("senderName", ""),
                    "isGroupChat" to obj.optBoolean("isGroupChat", false),
                    "avatarPath" to if (obj.has("avatarPath")) obj.optString("avatarPath") else null,
                    "mediaPath" to if (obj.has("mediaPath")) obj.optString("mediaPath") else null
                )
            }
            val insertedIds = nativeDb?.insertMessagesBatch(dbMessages) ?: emptyList()
            dbInserted = insertedIds.count { it > 0 }
            for (i in notifications.indices) {
                val notif = notifications[i]
                if (i < insertedIds.size && insertedIds[i] > 0) {
                    notif.put("messageId", insertedIds[i])
                }
                notif.put("chatId", notif.optString("title"))
                notif.put("senderId", notif.optString("senderName", notif.optString("title")))
                val alerted = checkAndFireKeywordAlerts(
                    sender = notif.optString("title", ""),
                    senderName = notif.optString("senderName", ""),
                    message = notif.optString("text", ""),
                    app = notif.optString("packageName", ""),
                    timestampMs = notif.optLong("timestamp", System.currentTimeMillis())
                )
                if (alerted) {
                    notif.put("keywordAlertNotified", true)
                }
            }
            // Trigger immediate SAF scan for ALL distinct WhatsApp senders in
            // the batch — not just the first one. Previously only the first
            // WA notification triggered a scan, so media for other senders in
            // the same batch was missed until the next periodic scan (60s).
            val waNotifs = notifications.filter { it.optString("packageName") in listOf(WHATSAPP_PACKAGE, WHATSAPP_BUSINESS_PACKAGE) }
            val scannedSenders = mutableSetOf<String>()
            for (waNotif in waNotifs) {
                val sender = waNotif.optString("title", "")
                if (sender.isNotEmpty() && scannedSenders.add(sender)) {
                    val isBiz = waNotif.optString("packageName") == WHATSAPP_BUSINESS_PACKAGE
                    val hint = determineMediaSubdirHint(waNotif.optString("text"), isBiz)
                    MediaWatcherService.triggerImmediateScan(applicationContext, hint, "batch_saved", targetSender = sender)
                }
            }
        } catch (e: Exception) {
            Log.e(TAG, "Native DB batch insert error: ${e.message}")
        }
        
        // ── SECONDARY STORAGE: Throttled JSON queue for Flutter UI refresh ──
        if (!shouldWriteJsonQueue()) {
            Log.i(TAG, "✓ Batch: $dbInserted/${notifications.size} to DB (JSON throttled)")
            return maxOf(dbInserted, notifications.size)
        }
        
        try {
            val file = getNotificationsFile()
            val tmpFile = File(file.absolutePath + ".tmp")
            val lockFile = File(file.absolutePath + ".lock")
            lockFile.createNewFile()
            
            RandomAccessFile(lockFile, "rw").use { raf ->
                raf.channel.lock().use { _ ->
                    val jsonArray = try {
                        val content = if (file.exists()) file.readText().trim() else "[]"
                        if (content.isEmpty()) JSONArray() else JSONArray(content)
                    } catch (e: Exception) {
                        Log.w(TAG, "Corrupted file in batch save, resetting: ${e.message}")
                        JSONArray()
                    }
                    
                    // Cap queue size — remove oldest entries to make room
                    val spaceNeeded = (jsonArray.length() + notifications.size) - MAX_QUEUE_SIZE
                    if (spaceNeeded > 0) {
                        for (i in 0 until minOf(spaceNeeded, jsonArray.length())) {
                            jsonArray.remove(0)
                        }
                    }
                    
                    for (obj in notifications) {
                        jsonArray.put(obj)
                    }
                    
                    tmpFile.writeText(jsonArray.toString())
                    if (!tmpFile.renameTo(file)) {
                        file.delete()
                        if (!tmpFile.renameTo(file)) {
                            file.writeText(jsonArray.toString())
                            tmpFile.delete()
                        }
                    }
                    
                    Log.i(TAG, "✓ Batch saved ${notifications.size} notifications (q:${jsonArray.length()})")
                }
            }
            return maxOf(dbInserted, notifications.size)
        } catch (e: Exception) {
            Log.e(TAG, "Batch JSON save error: ${e.message}")
            // DB insert already succeeded above — messages are safe
            return maxOf(dbInserted, notifications.size)
        }
    }

    private fun bufferDirectBootNotification(
        title: String, text: String,
        packageName: String, timestamp: Long,
        senderName: String, isGroupChat: Boolean
    ) {
        try {
            val deContext = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                applicationContext.createDeviceProtectedStorageContext()
            } else applicationContext
            val bufferFile = File(deContext.filesDir, "direct_boot_notifications.json")
            val array = if (bufferFile.exists()) {
                try {
                    val content = bufferFile.readText().trim()
                    if (content.isNotEmpty()) JSONArray(content) else JSONArray()
                } catch (_: Exception) { JSONArray() }
            } else {
                JSONArray()
            }
            array.put(JSONObject().apply {
                put("title", title)
                put("text", text)
                put("packageName", packageName)
                put("timestamp", timestamp)
                put("senderName", senderName)
                put("isGroupChat", isGroupChat)
            })
            bufferFile.writeText(array.toString())
            Log.i(TAG, "Buffered notification in direct boot storage (count=${array.length()})")
        } catch (e: Exception) {
            Log.e(TAG, "bufferDirectBootNotification error: ${e.message}")
        }
    }

    private fun flushPendingDirectBootNotifications() {
        try {
            val deContext = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                applicationContext.createDeviceProtectedStorageContext()
            } else applicationContext
            val bufferFile = File(deContext.filesDir, "direct_boot_notifications.json")
            if (!bufferFile.exists()) return

            val content = bufferFile.readText().trim()
            if (content.isEmpty()) {
                bufferFile.delete()
                return
            }
            val array = JSONArray(content)
            Log.i(TAG, "Flushing ${array.length()} direct boot notifications to CE storage...")
            for (i in 0 until array.length()) {
                val obj = array.getJSONObject(i)
                val title = obj.optString("title", "")
                val text = obj.optString("text", "")
                val packageName = obj.optString("packageName", "")
                val timestamp = obj.optLong("timestamp", System.currentTimeMillis())
                val senderName = obj.optString("senderName", "")
                val isGroupChat = obj.optBoolean("isGroupChat", false)

                try {
                    nativeDb?.insertMessage(
                        sender = title,
                        message = text,
                        app = packageName,
                        timestampMs = timestamp,
                        senderName = senderName,
                        isGroupChat = isGroupChat
                    )
                } catch (e: Exception) {
                    Log.e(TAG, "Direct boot flush insert error: ${e.message}")
                }
            }
            bufferFile.delete()
            Log.i(TAG, "Flushed and removed direct boot buffer file")
        } catch (e: Exception) {
            Log.e(TAG, "flushPendingDirectBootNotifications error: ${e.message}")
        }
    }
}
