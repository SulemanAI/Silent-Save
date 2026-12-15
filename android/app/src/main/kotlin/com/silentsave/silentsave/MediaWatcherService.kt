package com.silentsave.silentsave

import android.app.Service
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.PowerManager
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.util.Log
import androidx.documentfile.provider.DocumentFile
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile

/**
 * MediaWatcherService — captures WhatsApp media files (images, videos, voice notes)
 * that arrive while SilentSave is running, copies them to app-private storage, and
 * enqueues metadata for Flutter to read on its next poll cycle.
 *
 * ARCHITECTURE — why no direct SQLite access from Kotlin:
 *   sqflite holds a WAL connection while Flutter is alive. Opening a second raw
 *   connection from Kotlin risks "database is locked" errors and silent data loss.
 *   Instead we follow the same pattern as pending_notifications.json:
 *     1. Kotlin writes events to  media_queue.json  (atomic lock/rename)
 *     2. Flutter reads + clears the queue on resume / 10s poll
 *     3. Flutter owns all SQLite writes to media_attachments table
 *
 * LIFECYCLE:
 *   Non-foreground — relies on KeepAliveService process. Returns START_STICKY.
 *   No foregroundServiceType to avoid Android 14+ dataSync 6h budget.
 */
class MediaWatcherService : Service() {

    companion object {
        private const val TAG = "MediaWatcher"
        private const val PREFS_NAME = "media_watcher_prefs"
        private const val PREF_SAF_URI = "saf_tree_uri"
        private const val PREF_LAST_SCAN_TS_PREFIX = "last_scan_ts_"
        const val MEDIA_QUEUE_FILE = "media_queue.json"
        private const val MAX_QUEUE_ENTRIES = 500
        private const val WHATSAPP_PACKAGE = "com.whatsapp"
        private const val WHATSAPP_BUSINESS_PACKAGE = "com.whatsapp.w4b"

        @Volatile
        private var instance: MediaWatcherService? = null
        private var scanWakeLock: PowerManager.WakeLock? = null
        @Volatile
        private var pendingBurstScan: Triple<Uri, String?, String?>? = null

        /**
         * Triggers an immediate zero-touch scan with burst retries.
         * Acquires a 45-second WakeLock so the CPU remains active while scanning
         * and copying media even if the screen is off or the app is backgrounded.
         * Automatically released early as soon as the media matches.
         */
        @Volatile
        var latestActiveSender: String? = null
        @Volatile
        var latestActiveSenderTime: Long = 0L

        private val lastTriggerTimeBySender = java.util.concurrent.ConcurrentHashMap<String, Long>()

        fun triggerImmediateScan(
            context: Context, 
            hintSubdir: String? = null, 
            reason: String = "unknown",
            targetSender: String? = null
        ) {
            val senderKey = targetSender ?: "_global_"
            val now = System.currentTimeMillis()
            val lastTime = lastTriggerTimeBySender[senderKey] ?: 0L
            if (now - lastTime < 1800L) {
                Log.d(TAG, "triggerImmediateScan: throttled for '$senderKey' (${now - lastTime}ms since last scan)")
                return
            }
            lastTriggerTimeBySender[senderKey] = now

            Log.i(TAG, "triggerImmediateScan: hint=$hintSubdir reason=$reason targetSender=$targetSender")
            if (!targetSender.isNullOrBlank()) {
                latestActiveSender = targetSender
                latestActiveSenderTime = now
            }
            val treeUri = getPersistedUri(context) ?: run {
                Log.w(TAG, "triggerImmediateScan: No SAF URI persisted")
                return
            }

            try {
                if (scanWakeLock == null) {
                    val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
                    scanWakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "SilentSave::MediaScanWakeLock").apply {
                        setReferenceCounted(false)
                    }
                }
                scanWakeLock?.acquire(15_000L)
            } catch (e: Exception) {
                Log.w(TAG, "WakeLock acquire error: ${e.message}")
            }

            val currentInstance = instance
            if (currentInstance != null) {
                currentInstance.scheduleBurstScans(treeUri, hintSubdir, targetSender)
            } else {
                pendingBurstScan = Triple(treeUri, hintSubdir, targetSender)
                start(context)
            }
        }

        private val WA_MEDIA_SUBDIRS = setOf(
            "WhatsApp Images",
            "WhatsApp Video",
            "WhatsApp Voice Notes",
            "WhatsApp Audio",
            "WhatsApp Animated Gifs",
            "WhatsApp Documents",
            "WhatsApp Stickers",
            "WhatsApp Business Images",
            "WhatsApp Business Video",
            "WhatsApp Business Voice Notes",
            "WhatsApp Business Audio",
            "WhatsApp Business Animated Gifs",
            "WhatsApp Business Documents",
            "WhatsApp Business Stickers"
        )

        private val MIME_TO_TYPE = mapOf(
            "image/" to "image",
            "video/" to "video",
            "audio/" to "audio"
        )

        fun start(context: Context) {
            context.startService(Intent(context, MediaWatcherService::class.java))
            Log.i(TAG, "start requested")
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, MediaWatcherService::class.java))
        }

        fun saveSafUriAndStart(context: Context, treeUri: Uri) {
            context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit().putString(PREF_SAF_URI, treeUri.toString()).commit()
            Log.i(TAG, "SAF URI persisted: $treeUri")
            start(context.applicationContext)
        }

        fun onSafUriGranted(context: Context, treeUri: Uri) {
            try {
                context.contentResolver.takePersistableUriPermission(
                    treeUri, Intent.FLAG_GRANT_READ_URI_PERMISSION
                )
                saveSafUriAndStart(context, treeUri)
            } catch (e: SecurityException) {
                Log.e(TAG, "SAF persist failed (OEM restriction?): ${e.message}")
            } catch (e: Exception) {
                Log.e(TAG, "SAF persist error: ${e.message}")
            }
        }

        fun getPersistedUri(context: Context): Uri? {
            return try {
                val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                val uriStr = prefs.getString(PREF_SAF_URI, null) ?: return null
                val uri = Uri.parse(uriStr)
                val stillGranted = context.contentResolver.persistedUriPermissions
                    .any { it.uri == uri && it.isReadPermission }
                if (!stillGranted) {
                    Log.w(TAG, "SAF URI revoked — clearing")
                    prefs.edit().remove(PREF_SAF_URI).apply()
                    null
                } else uri
            } catch (e: Exception) {
                Log.e(TAG, "getPersistedUri error: ${e.message}"); null
            }
        }

        fun hasSafPermission(context: Context): Boolean = getPersistedUri(context) != null

        fun getMediaAttachmentsDir(context: Context): File =
            File(context.filesDir, "media_attachments").also { if (!it.exists()) it.mkdirs() }

        fun getMediaQueueFile(context: Context): File =
            File(context.filesDir, MEDIA_QUEUE_FILE)
    }

    private val ioThread = HandlerThread("MediaWatcherIO").also { it.start() }
    private val ioHandler = Handler(ioThread.looper)
    private val contentObservers = mutableListOf<Pair<Uri, ContentObserver>>()
    private val prefs by lazy { getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE) }
    private var nativeDb: NativeDatabaseHelper? = null
    private var periodicScanRunnable: Runnable? = null
    private var cachedTreeUri: Uri? = null

    // ── Seen-files tracking (zero-touch "only copy what is NEW") ─────────────────
    // A directory entry is "new" when its document id has never been seen before,
    // regardless of its modification time (gallery photos carry old camera mtimes).
    // Persisted so restarts don't re-copy history. The first scan of each sub-folder
    // only baselines existing files (except those modified in the last 10 minutes).
    private val knownFiles: MutableSet<String> =
        java.util.Collections.newSetFromMap(java.util.concurrent.ConcurrentHashMap<String, Boolean>())

    private fun knownFilesStore() = File(applicationContext.filesDir, "media_known.txt")

    private fun loadKnownFiles() {
        try {
            val f = knownFilesStore()
            if (f.exists()) {
                val lines = f.readLines()
                if (lines.size > 800 || f.length() > 100_000L) {
                    val recent = lines.takeLast(400)
                    f.writeText(recent.joinToString("\n") + "\n")
                    recent.forEach { if (it.isNotBlank()) knownFiles.add(it) }
                } else {
                    lines.forEach { if (it.isNotBlank()) knownFiles.add(it) }
                }
            }
            Log.i(TAG, "Loaded ${knownFiles.size} known file ids")
        } catch (e: Exception) { Log.w(TAG, "loadKnownFiles: ${e.message}") }
    }

    private fun markKnown(key: String) {
        if (knownFiles.size > 1000) {
            // Keep memory footprint and file bounded
            val iter = knownFiles.iterator()
            var removed = 0
            while (iter.hasNext() && removed < 300) {
                iter.next()
                iter.remove()
                removed++
            }
            try {
                knownFilesStore().writeText(knownFiles.joinToString("\n") + "\n")
            } catch (_: Exception) {}
        }
        if (knownFiles.add(key)) {
            try { knownFilesStore().appendText(key + "\n") } catch (_: Exception) {}
        }
    }

    private fun isBaselineDone(subdirName: String) = prefs.getBoolean("baseline_$subdirName", false)

    override fun onCreate() {
        super.onCreate()
        instance = this
        loadKnownFiles()
        Log.i(TAG, "CREATED")
        try {
            nativeDb = NativeDatabaseHelper.getInstance(applicationContext)
            Log.i(TAG, "NativeDatabaseHelper initialized in MediaWatcher")
        } catch (e: Exception) {
            Log.e(TAG, "NativeDatabaseHelper init failed: ${e.message}")
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Log.i(TAG, "onStartCommand")
        if (!isWhatsAppInstalled()) {
            Log.i(TAG, "WhatsApp not installed — standing down")
            stopSelf(); return START_NOT_STICKY
        }
        val treeUri = getPersistedUri(applicationContext)
        if (treeUri == null) {
            Log.i(TAG, "No SAF URI — waiting for user grant"); return START_STICKY
        }
        cachedTreeUri = treeUri
        registerObservers(treeUri)
        ioHandler.post { scanAllSubdirs(treeUri) }
        startPeriodicScan()

        pendingBurstScan?.let { (uri, hint, sender) ->
            pendingBurstScan = null
            scheduleBurstScans(uri, hint, sender)
        }

        return START_STICKY
    }

    override fun onDestroy() {
        if (instance == this) instance = null
        Log.w(TAG, "onDestroy — unregistering observers")
        burstScanRunnables.values.forEach { list ->
            list.forEach { ioHandler.removeCallbacks(it) }
        }
        burstScanRunnables.clear()
        stopPeriodicScan()
        unregisterObservers()
        ioThread.quitSafely()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    // ── Burst scans ────────────────────────────────────────────────────────

    // Tracks pending burst runnables per sender so scans for Sender A are not
    // cancelled when a notification from Sender B arrives.
    private val burstScanRunnables = java.util.concurrent.ConcurrentHashMap<String, MutableList<Runnable>>()
    private val subdirUriMap = java.util.concurrent.ConcurrentHashMap<String, Uri>()

    fun cancelBurstScans(targetSender: String? = null) {
        val key = targetSender ?: "_all_"
        if (key == "_all_") {
            burstScanRunnables.values.forEach { list ->
                list.forEach { ioHandler.removeCallbacks(it) }
            }
            burstScanRunnables.clear()
        } else {
            burstScanRunnables.remove(key)?.forEach { ioHandler.removeCallbacks(it) }
        }
        try {
            if (burstScanRunnables.isEmpty() && scanWakeLock?.isHeld == true) {
                scanWakeLock?.release()
                Log.d(TAG, "Burst scans cancelled & WakeLock released early")
            }
        } catch (_: Exception) {}
    }

    fun scheduleBurstScans(treeUri: Uri, hintSubdir: String? = null, targetSender: String? = null) {
        val senderKey = targetSender ?: "_global_"

        // Only cancel previous pending scans for THIS sender, preserving other senders' scans
        burstScanRunnables.remove(senderKey)?.forEach { ioHandler.removeCallbacks(it) }

        val runnablesForSender = mutableListOf<Runnable>()
        burstScanRunnables[senderKey] = runnablesForSender

        val isVideoHint = hintSubdir?.contains("Video", ignoreCase = true) == true
        val delays = if (isVideoHint) {
            listOf(0L, 800L, 2500L, 6000L, 12000L)
        } else {
            listOf(0L, 500L, 1500L, 4000L, 10000L)
        }
        for (delay in delays) {
            val runnable = object : Runnable {
                override fun run() {
                    Log.d(TAG, "Executing burst scan (delay=${delay}ms, hint=$hintSubdir, sender=$targetSender)")

                    // 1. FAST MEDIASTORE SCAN: Executes in 1-2ms and catches incoming photos/videos instantly!
                    if (scanMediaStore(hintSubdir, targetSender)) {
                        Log.i(TAG, "Fast scan captured media, cancelling subsequent bursts for '$targetSender'")
                        cancelBurstScans(targetSender)
                        return
                    }

                    // 2. TARGETED SAF SCAN: Scan the specific folder matching hintSubdir
                    if (hintSubdir != null) {
                        scanSubdirByName(treeUri, hintSubdir, targetSender)
                    } else {
                        // Fast targeted scans for both common media folders when hint is not specific
                        scanSubdirByName(treeUri, "WhatsApp Video", targetSender)
                        scanSubdirByName(treeUri, "WhatsApp Images", targetSender)
                        if (delay == 0L || delay >= 6000L) {
                            scanAllSubdirs(treeUri, targetSender)
                        }
                    }

                    synchronized(runnablesForSender) {
                        runnablesForSender.remove(this)
                        if (runnablesForSender.isEmpty()) {
                            burstScanRunnables.remove(senderKey, runnablesForSender)
                            if (burstScanRunnables.isEmpty()) {
                                try {
                                    if (scanWakeLock?.isHeld == true) {
                                        scanWakeLock?.release()
                                        Log.d(TAG, "All burst scans completed & WakeLock released")
                                    }
                                } catch (_: Exception) {}
                            }
                        }
                    }
                }
            }
            synchronized(runnablesForSender) {
                runnablesForSender.add(runnable)
            }
            if (delay == 0L) {
                ioHandler.post(runnable)
            } else {
                ioHandler.postDelayed(runnable, delay)
            }
        }
    }

    private fun scanSubdirByName(treeUri: Uri, subdirName: String, targetSender: String? = null): Int {
        var uri = subdirUriMap[subdirName]
        if (uri == null) {
            try {
                val root = DocumentFile.fromTreeUri(applicationContext, treeUri)
                val targetDoc = root?.findFile(subdirName) 
                    ?: root?.findFile("Media")?.findFile(subdirName)
                if (targetDoc != null && targetDoc.isDirectory) {
                    uri = targetDoc.uri
                    subdirUriMap[subdirName] = uri
                }
            } catch (e: Exception) {
                Log.d(TAG, "scanSubdirByName locate error: ${e.message}")
            }
        }
        return if (uri != null) {
            scanSubdir(treeUri, uri, subdirName, targetSender)
        } else 0
    }

    /**
     * Fast MediaStore scan for recently added media.
     * Executes in 1-2 milliseconds using indexed SQLite system database.
     * Returns true if a new file was successfully copied and linked.
     */
    private fun scanMediaStore(hintSubdir: String?, targetSender: String?): Boolean {
        try {
            val isVideo = hintSubdir?.contains("Video", ignoreCase = true) == true
            val isAudio = hintSubdir?.contains("Audio", ignoreCase = true) == true || 
                          hintSubdir?.contains("Voice Notes", ignoreCase = true) == true

            // Determine target query URIs. If hint is unknown/null, query BOTH Images and Videos!
            val queryTargets = when {
                isVideo -> listOf(MediaStore.Video.Media.EXTERNAL_CONTENT_URI to "video")
                isAudio -> listOf(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI to "audio")
                hintSubdir?.contains("Images", ignoreCase = true) == true -> listOf(MediaStore.Images.Media.EXTERNAL_CONTENT_URI to "image")
                else -> listOf(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI to "image",
                    MediaStore.Video.Media.EXTERNAL_CONTENT_URI to "video"
                )
            }

            // Look back up to 2 minutes for freshly arrived media
            val nowSec = System.currentTimeMillis() / 1000L
            val cutoffSec = nowSec - 120L

            val projection = arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DATA,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.DATE_ADDED,
                MediaStore.MediaColumns.DATE_MODIFIED
            )

            val selection = "${MediaStore.MediaColumns.DATE_ADDED} >= ? AND (" +
                    "${MediaStore.MediaColumns.DATA} LIKE '%com.whatsapp%' OR " +
                    "${MediaStore.MediaColumns.DATA} LIKE '%WhatsApp%')"
            val selectionArgs = arrayOf(cutoffSec.toString())
            val sortOrder = "${MediaStore.MediaColumns.DATE_ADDED} DESC"

            for ((contentUri, mediaType) in queryTargets) {
                contentResolver.query(contentUri, projection, selection, selectionArgs, sortOrder)?.use { cursor ->
                    val idIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                    val dataIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DATA)
                    val nameIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
                    val sizeIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                    val addedIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_ADDED)

                    var checkedCount = 0
                    while (cursor.moveToNext() && checkedCount < 5) {
                        checkedCount++
                        val id = cursor.getLong(idIdx)
                        val dataPath = cursor.getString(dataIdx) ?: continue
                        val displayName = cursor.getString(nameIdx) ?: File(dataPath).name
                        val size = cursor.getLong(sizeIdx)
                        val addedSec = cursor.getLong(addedIdx)

                        if (size <= 0L) continue
                        if (displayName.startsWith(".") || displayName == ".nomedia") continue
                        if (dataPath.contains("/Sent/") || dataPath.contains("/.Shared/")) continue

                        val knownKey = "mediastore|$id|$displayName"
                        if (knownFiles.contains(knownKey)) continue

                        val itemUri = ContentUris.withAppendedId(contentUri, id)
                        val destDir = getMediaAttachmentsDir(applicationContext)
                        val safeName = displayName.replace(Regex("[^a-zA-Z0-9._-]"), "_")
                        val destFile = File(destDir, safeName)

                        // Skip if already copied & linked
                        if (destFile.exists() && destFile.length() == size &&
                            (linkedPaths.contains(destFile.absolutePath) || nativeDb?.isMediaAlreadyLinked(destFile.absolutePath) == true)) {
                            markKnown(knownKey)
                            continue
                        }

                        // Copy file to private storage
                        val path = copyToPrivateStorage(itemUri, displayName, size)
                        if (path != null && File(path).length() == size) {
                            markKnown(knownKey)
                            val captureTime = if (addedSec > 0) addedSec * 1000L else System.currentTimeMillis()
                            Log.i(TAG, "✓ MediaStore fast-captured $displayName (${size}B) for sender '$targetSender'")
                            processMediaEvent(itemUri.toString(), mediaType, path, captureTime, size, displayName, 0, targetSender)
                            return true
                        }
                    }
                }
            }
        } catch (e: Exception) {
            Log.d(TAG, "scanMediaStore error: ${e.message}")
        }
        return false
    }

    // ── ContentObserver registration ──────────────────────────────────────

    private fun registerObservers(treeUri: Uri) {
        unregisterObservers()
        try {
            val rootDoc = DocumentFile.fromTreeUri(applicationContext, treeUri)
            if (rootDoc == null || !rootDoc.exists()) {
                Log.w(TAG, "SAF root invalid: $treeUri"); return
            }
            var registered = 0
            try {
                fun registerMatching(parent: DocumentFile) {
                    parent.listFiles().forEach { subdir ->
                        val name = subdir.name ?: return@forEach
                        if (name !in WA_MEDIA_SUBDIRS) return@forEach
                        subdirUriMap[name] = subdir.uri
                        val obs = makeObserver(treeUri, subdir.uri, name)
                        contentResolver.registerContentObserver(subdir.uri, true, obs)
                        contentObservers.add(Pair(subdir.uri, obs))
                        registered++
                        Log.i(TAG, "Observer registered: $name")
                    }
                }
                registerMatching(rootDoc)
                if (registered == 0) {
                    // Check if user selected WhatsApp parent folder containing "Media"
                    rootDoc.findFile("Media")?.takeIf { it.isDirectory }?.let { mediaDoc ->
                        registerMatching(mediaDoc)
                    }
                }
                if (registered == 0 && (rootDoc.name ?: "") in WA_MEDIA_SUBDIRS) {
                    val obs = makeObserver(treeUri, rootDoc.uri, rootDoc.name ?: "root")
                    contentResolver.registerContentObserver(rootDoc.uri, true, obs)
                    contentObservers.add(Pair(rootDoc.uri, obs))
                    registered++
                }
            } catch (e: Exception) {
                Log.e(TAG, "listFiles error: ${e.message}")
            }
            if (registered == 0) {
                Log.w(TAG, "No WA subdirs found — root observer fallback")
                val obs = makeObserver(treeUri, treeUri, "root")
                contentResolver.registerContentObserver(treeUri, true, obs)
                contentObservers.add(Pair(treeUri, obs))
            }
            // Also observe system MediaStore for instant change notifications
            registerMediaStoreObservers()
        } catch (e: SecurityException) {
            Log.e(TAG, "SecurityException — permission revoked: ${e.message}")
            getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit().remove(PREF_SAF_URI).apply()
        } catch (e: Exception) {
            Log.e(TAG, "registerObservers error: ${e.message}")
        }
    }

    private fun registerMediaStoreObservers() {
        try {
            val mediaStoreUris = listOf(
                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                MediaStore.Files.getContentUri("external")
            )
            val msObserver = object : ContentObserver(ioHandler) {
                override fun onChange(selfChange: Boolean, uri: Uri?) {
                    Log.d(TAG, "MediaStore onChange fired: uri=$uri")
                    val treeUri = cachedTreeUri ?: getPersistedUri(applicationContext) ?: return
                    scheduleBurstScans(treeUri, null)
                }
            }
            for (msUri in mediaStoreUris) {
                try {
                    contentResolver.registerContentObserver(msUri, true, msObserver)
                    contentObservers.add(Pair(msUri, msObserver))
                    Log.i(TAG, "MediaStore observer registered: $msUri")
                } catch (e: Exception) {
                    Log.w(TAG, "MediaStore observer failed for $msUri: ${e.message}")
                }
            }
        } catch (e: Exception) {
            Log.e(TAG, "registerMediaStoreObservers error: ${e.message}")
        }
    }

    private val scanRunnables = mutableMapOf<String, Runnable>()

    private fun makeObserver(treeUri: Uri, subdirUri: Uri, name: String) =
        object : ContentObserver(ioHandler) {
            override fun onChange(selfChange: Boolean, uri: Uri?) {
                Log.d(TAG, "onChange fired: '$name' (selfChange=$selfChange)")
                val key = subdirUri.toString()
                // ── SENDER-SAFETY: Do NOT read latestActiveSender here ──────────────────
                // ContentObserver fires for ANY WhatsApp directory change, not only the one
                // triggered by the current chat's notification. Reading the global
                // latestActiveSender causes media from Chat A to be attributed to the last
                // active user (Chat B). The notification-driven burst scans scheduled by
                // triggerImmediateScan() already pass the correct targetSender directly —
                // zero-touch matching is handled there. ContentObserver scans must use
                // targetSender = null so files are matched strictly by timestamp + media-type
                // (matchAndLinkMedia Pass 2) or reverse-linked when the real notification
                // arrives (linkWaitingMediaToMessage).
                // ────────────────────────────────────────────────────────────────────────

                // 1. INSTANT CAPTURE: Run immediately without debounce to beat "Delete for Everyone"
                ioHandler.post { scanSubdir(treeUri, subdirUri, name, null) }

                // 2. DELAYED CAPTURE: Run again 1500ms later to catch large videos that take time to finish downloading
                scanRunnables[key]?.let { ioHandler.removeCallbacks(it) }
                val runnable = Runnable {
                    scanSubdir(treeUri, subdirUri, name, null)
                }
                scanRunnables[key] = runnable
                ioHandler.postDelayed(runnable, 1500)
            }
        }


    private fun unregisterObservers() {
        contentObservers.forEach { (uri, obs) ->
            try { contentResolver.unregisterContentObserver(obs) } catch (_: Exception) {}
        }
        contentObservers.clear()
    }

    // ── Periodic fallback scan (every 60 s) ───────────────────────────────

    private fun startPeriodicScan() {
        stopPeriodicScan()
        periodicScanRunnable = object : Runnable {
            override fun run() {
                val uri = cachedTreeUri ?: getPersistedUri(applicationContext)
                if (uri != null) {
                    cachedTreeUri = uri
                    ioHandler.post { scanAllSubdirs(uri) }
                }
                ioHandler.postDelayed(this, 60_000L)
            }
        }.also { ioHandler.postDelayed(it, 60_000L) }
    }

    private fun stopPeriodicScan() {
        periodicScanRunnable?.let { ioHandler.removeCallbacks(it) }
        periodicScanRunnable = null
    }

    // ── File scanning ─────────────────────────────────────────────────────

    private fun scanAllSubdirs(treeUri: Uri, targetSender: String? = null) {
        try {
            val root = DocumentFile.fromTreeUri(applicationContext, treeUri) ?: return
            if (!root.exists()) return
            var scanned = 0
            root.listFiles().forEach { sub ->
                val n = sub.name ?: return@forEach
                if (n in WA_MEDIA_SUBDIRS) {
                    subdirUriMap[n] = sub.uri
                    scanSubdir(treeUri, sub.uri, n, targetSender)
                    scanned++
                }
            }
            // Fallback: If no subdirs matched directly, check for a "Media" directory
            if (scanned == 0) {
                root.findFile("Media")?.takeIf { it.isDirectory }?.listFiles()?.forEach { sub ->
                    val n = sub.name ?: return@forEach
                    if (n in WA_MEDIA_SUBDIRS) {
                        subdirUriMap[n] = sub.uri
                        scanSubdir(treeUri, sub.uri, n, targetSender)
                        scanned++
                    }
                }
            }
            // Fallback: If root itself is a WhatsApp media directory
            if (scanned == 0 && (root.name ?: "") in WA_MEDIA_SUBDIRS) {
                val rName = root.name ?: "root"
                subdirUriMap[rName] = root.uri
                scanSubdir(treeUri, root.uri, rName, targetSender)
            }
        } catch (e: Exception) { Log.e(TAG, "scanAllSubdirs: ${e.message}") }
    }

    private fun scanSubdir(treeUri: Uri, subdirUri: Uri, subdirName: String, targetSender: String? = null): Int {
        try {
            val lastScanKey = "$PREF_LAST_SCAN_TS_PREFIX$subdirName"
            val scanStart  = System.currentTimeMillis()
            val cutoffTime = scanStart - 24 * 60 * 60 * 1000L // 24-hour window for active captures
            val baselineDone = isBaselineDone(subdirName)

            val initialDocId: String = try {
                DocumentsContract.getDocumentId(subdirUri)
            } catch (_: Exception) {
                try { DocumentsContract.getTreeDocumentId(subdirUri) }
                catch (e: Exception) { Log.e(TAG, "No docId for $subdirName: ${e.message}"); return 0 }
            }

            var found = 0
            val queue = mutableListOf(initialDocId)

            while (queue.isNotEmpty()) {
                val currentDocId = queue.removeAt(0)
                val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, currentDocId)
                
                val unstableClient = try {
                    contentResolver.acquireUnstableContentProviderClient(childrenUri)
                } catch (_: Exception) { null }

                val cursor = try {
                    val projection = arrayOf(
                        DocumentsContract.Document.COLUMN_DOCUMENT_ID,   // 0
                        DocumentsContract.Document.COLUMN_DISPLAY_NAME,  // 1
                        DocumentsContract.Document.COLUMN_MIME_TYPE,     // 2
                        DocumentsContract.Document.COLUMN_SIZE,          // 3
                        DocumentsContract.Document.COLUMN_LAST_MODIFIED  // 4
                    )
                    if (unstableClient != null) {
                        unstableClient.query(childrenUri, projection, null, null, null)
                    } else {
                        contentResolver.query(childrenUri, projection, null, null, null)
                    }
                } catch (e: Exception) { 
                    Log.e(TAG, "query($subdirName): ${e.message}")
                    null 
                } finally {
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                            unstableClient?.close()
                        } else {
                            @Suppress("DEPRECATION")
                            unstableClient?.release()
                        }
                    } catch (_: Exception) {}
                }

                if (cursor == null) continue

                val pendingDirs = mutableListOf<Pair<String, String>>() // (docId, name)

                cursor?.use { c ->
                    while (c.moveToNext()) {
                        try {
                            val docId    = c.getString(0) ?: continue
                            val name     = c.getString(1) ?: continue
                            val mime     = c.getString(2) ?: "application/octet-stream"
                            val size     = c.getLong(3)
                            val rawModified = c.getLong(4)

                            if (mime == DocumentsContract.Document.MIME_TYPE_DIR) {
                                // Skip Sent, .Shared, .Links, .Statuses, and cache folders
                                if (name != "Sent" && name != ".Shared" && !name.startsWith(".")) {
                                    pendingDirs.add(Pair(docId, name))
                                }
                                continue
                            }

                            if (name.startsWith(".") || name == ".nomedia" || name.endsWith(".thumb")) continue

                            // Skip empty or incomplete downloads
                            if (size <= 0L) {
                                Log.d(TAG, "Skipping empty/incomplete file: $name (size=$size)")
                                continue
                            }

                            val safeName = name.replace(Regex("[^a-zA-Z0-9._-]"), "_")
                            val destDir  = getMediaAttachmentsDir(applicationContext)
                            val destFile = File(destDir, safeName)

                            // ZERO-TOUCH "NEW FILE" DETECTION (replaces the old mtime/24h heuristic,
                            // which made every notification burst re-copy ALL historical files).
                            // Unseen document id => new file => copy immediately, whatever its mtime.
                            val knownKey = "$subdirName|$docId"
                            if (knownFiles.contains(knownKey)) continue

                            // Fast timestamp cutoff: Only examine files modified in the last 15 minutes.
                            // This skips 99.9% of historical media files immediately without touching disk or DB.
                            val modMs = when {
                                rawModified > 1_000_000_000_000L -> rawModified
                                rawModified in 1_000_000_000L..999_999_999_999L -> rawModified * 1000L
                                else -> 0L
                            }
                            if (modMs > 0L && (scanStart - modMs) > 15 * 60 * 1000L) {
                                markKnown(knownKey)
                                continue
                            }

                            if (!baselineDone) {
                                val recentlyModified = modMs > 0L && scanStart - modMs in 0..(10 * 60 * 1000L)
                                if (!recentlyModified) { markKnown(knownKey); continue }
                            }

                            // Skip files that have already been copied and successfully linked
                            if (destFile.exists() && destFile.length() == size && (linkedPaths.contains(destFile.absolutePath) || nativeDb?.isMediaAlreadyLinked(destFile.absolutePath) == true)) {
                                markKnown(knownKey)
                                continue
                            }

                            val fileUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
                            val type    = mimeToMediaType(mime, name)
                            found++

                            val path = copyToPrivateStorage(fileUri, name, size)
                            if (path != null) {
                                // Only mark as seen once the copy is complete (size matches);
                                // a still-downloading file will be re-copied on the next pass.
                                if (File(path).length() == size) markKnown(knownKey)
                                // For audio (voice notes), normalize rawModified whether in milliseconds, seconds, or unpopulated (0)
                                val modMs = when {
                                    rawModified > 1_000_000_000_000L -> rawModified
                                    rawModified in 1_000_000_000L..999_999_999_999L -> rawModified * 1000L
                                    else -> scanStart
                                }
                                val captureTime = if (type == "audio") modMs else scanStart

                                // SENDER-SAFETY:
                                // Newly copied files arriving during an active burst scan for targetSender belong to targetSender.
                                // For audio: if modMs is within 3 minutes of scanStart or unpopulated (0), targetSender is safely attributed.
                                val fileSender = if (targetSender != null) {
                                    if (type == "audio") {
                                        val isRecentAudio = if (rawModified > 0) Math.abs(modMs - scanStart) <= 180_000L else true
                                        if (isRecentAudio) targetSender else null
                                    } else {
                                        targetSender
                                    }
                                } else {
                                    null
                                }

                                processMediaEvent(fileUri.toString(), type, path, captureTime, size, name, 0, fileSender)
                            }
                        } catch (e: Exception) { Log.e(TAG, "file processing: ${e.message}") }
                    }
                }

                // Prioritize subdirectories intelligently
                if (pendingDirs.isNotEmpty()) {
                    if (subdirName.contains("Voice Notes")) {
                        // WhatsApp Voice Notes has weekly folders (e.g. 202637, 202636).
                        // Separate numeric folders from non-numeric so stray directories don't disrupt chronological sort.
                        val (numericFolders, otherFolders) = pendingDirs.partition {
                            it.second.matches(Regex("^\\d{4,8}$"))
                        }
                        val sortedWeekly = numericFolders.sortedByDescending { it.second }.take(3)
                        for (dir in sortedWeekly) queue.add(dir.first)
                        // If any non-numeric folders exist (e.g. backup or custom), inspect up to 2
                        for (dir in otherFolders.take(2)) queue.add(dir.first)
                    } else if (subdirName.contains("Video")) {
                        // In WhatsApp Video, prioritize "Private" folder first because incoming videos arrive there
                        val (privateDirs, otherDirs) = pendingDirs.partition { it.second.equals("Private", ignoreCase = true) }
                        for (dir in privateDirs) queue.add(dir.first)
                        for (dir in otherDirs) queue.add(dir.first)
                    } else {
                        for (dir in pendingDirs) queue.add(dir.first)
                    }
                }
            }
            if (found > 0) Log.i(TAG, "scan $subdirName: $found file(s) checked")
            prefs.edit().putLong(lastScanKey, scanStart).putBoolean("baseline_$subdirName", true).apply()
            return found
        } catch (e: Exception) { 
            Log.e(TAG, "scanSubdir($subdirName): ${e.message}")
            return 0
        }
    }

    // ── File copy ─────────────────────────────────────────────────────────

    private fun copyToPrivateStorage(sourceUri: Uri, displayName: String, sizeBytes: Long): String? {
        return try {
            val destDir  = getMediaAttachmentsDir(applicationContext)
            val safeName = displayName.replace(Regex("[^a-zA-Z0-9._-]"), "_")
            val destFile = File(destDir, safeName)
            
            // Fix 1: If already copied with matching size, return the EXISTING path
            // instead of null. Returning null caused the caller to skip processMediaEvent,
            // which meant re-scans could never attempt DB matching for already-copied files.
            if (destFile.exists() && destFile.length() == sizeBytes) {
                Log.d(TAG, "Already copied (same size): ${destFile.name}")
                return destFile.absolutePath
            }

            contentResolver.openInputStream(sourceUri)?.use { input ->
                FileOutputStream(destFile).use { out ->
                    val buf = ByteArray(65536); var n: Int
                    while (input.read(buf).also { n = it } != -1) out.write(buf, 0, n)
                    out.flush()
                }
            }
            Log.i(TAG, "Copied: ${destFile.name} (${destFile.length()}B)")
            destFile.absolutePath
        } catch (e: SecurityException) {
            Log.e(TAG, "SecurityException copying $displayName: ${e.message}"); null
        } catch (e: Exception) {
            Log.e(TAG, "copy error ($displayName): ${e.message}"); null
        }
    }

    // ── Queue writer ──────────────────────────────────────────────────────

    // Tracks files that have been successfully linked or are currently being retried,
    // so periodic scans don't redundantly schedule retries.
    private val linkedPaths = java.util.Collections.synchronizedSet(mutableSetOf<String>())
    private val pendingRetries = java.util.Collections.synchronizedSet(mutableSetOf<String>())

    private fun processMediaEvent(
        originalUri: String, mediaType: String, privatePath: String,
        fileTimestampMs: Long, sizeBytes: Long, displayName: String,
        retryCount: Int = 0, targetSender: String? = null
    ) {
        // Skip if this file was already successfully linked
        if (linkedPaths.contains(privatePath)) return

        // Also check if already linked in SQLite database!
        if (nativeDb?.isMediaAlreadyLinked(privatePath) == true) {
            linkedPaths.add(privatePath)
            return
        }

        // On initial call (not a retry), skip if we're already retrying this file
        if (retryCount == 0 && pendingRetries.contains(privatePath)) return

        // Attempt native zero-touch matching immediately
        val matched = nativeDb?.matchAndLinkMedia(
            fileName = displayName,
            mediaPath = privatePath,
            mediaType = mediaType,
            fileTimestamp = fileTimestampMs,
            originalUri = originalUri,
            fileSizeBytes = sizeBytes,
            targetSender = targetSender
        ) == true

        if (matched) {
            Log.i(TAG, "Zero-touch matched media: $displayName ($targetSender)")
            linkedPaths.add(privatePath)
            pendingRetries.remove(privatePath)
            if (!targetSender.isNullOrBlank()) {
                cancelBurstScans(targetSender)
            }
            // Cap linkedPaths to prevent memory leak
            if (linkedPaths.size > 500) {
                val iter = linkedPaths.iterator()
                if (iter.hasNext()) { iter.next(); iter.remove() }
            }
            return
        }

        // Handle Case B race condition: SAF file copied before notification arrives
        when (retryCount) {
            0 -> {
                Log.d(TAG, "Match failed for $displayName. Retrying in 3s...")
                pendingRetries.add(privatePath)
                ioHandler.postDelayed({
                    processMediaEvent(originalUri, mediaType, privatePath, fileTimestampMs, sizeBytes, displayName, 1, targetSender)
                }, 3000)
            }
            1 -> {
                Log.d(TAG, "Match failed (retry 1) for $displayName. Retrying in 7s...")
                ioHandler.postDelayed({
                    processMediaEvent(originalUri, mediaType, privatePath, fileTimestampMs, sizeBytes, displayName, 2, targetSender)
                }, 7000)
            }
            else -> {
                Log.w(TAG, "All retries failed for $displayName. Queueing to JSON fallback.")
                pendingRetries.remove(privatePath)
                enqueueToJSON(originalUri, mediaType, privatePath, fileTimestampMs, sizeBytes, displayName, targetSender)
            }
        }
    }

    private fun enqueueToJSON(
        originalUri: String, mediaType: String, privatePath: String?,
        fileTimestampMs: Long, sizeBytes: Long, displayName: String,
        targetSender: String? = null
    ) {
        try {
            val event = JSONObject().apply {
                put("originalUri", originalUri)
                put("mediaType", mediaType)
                if (privatePath != null) put("filePath", privatePath)
                put("fileTimestampMs", fileTimestampMs)
                put("sizeBytes", sizeBytes)
                put("displayName", displayName)
                if (!targetSender.isNullOrEmpty()) put("targetSender", targetSender)
            }
            val file     = getMediaQueueFile(applicationContext)
            val lockFile = File(file.absolutePath + ".lock")
            val tmpFile  = File(file.absolutePath + ".tmp")
            lockFile.createNewFile()

            RandomAccessFile(lockFile, "rw").use { raf ->
                raf.channel.lock().use { _ ->
                    val arr = try {
                        val txt = if (file.exists()) file.readText().trim() else "[]"
                        if (txt.isEmpty()) JSONArray() else JSONArray(txt)
                    } catch (_: Exception) { JSONArray() }

                    while (arr.length() >= MAX_QUEUE_ENTRIES) arr.remove(0)
                    arr.put(event)

                    tmpFile.writeText(arr.toString())
                    if (!tmpFile.renameTo(file)) {
                        file.delete()
                        if (!tmpFile.renameTo(file)) { file.writeText(arr.toString()); tmpFile.delete() }
                    }
                    Log.i(TAG, "Enqueued to fallback: $displayName (q=${arr.length()})")
                }
            }
        } catch (e: Exception) { Log.e(TAG, "enqueue error: ${e.message}") }
    }

    // ── Utilities ─────────────────────────────────────────────────────────

    private fun isWhatsAppInstalled(): Boolean = try {
        applicationContext.packageManager.getPackageInfo(WHATSAPP_PACKAGE, 0); true
    } catch (_: PackageManager.NameNotFoundException) {
        try { applicationContext.packageManager.getPackageInfo(WHATSAPP_BUSINESS_PACKAGE, 0); true }
        catch (_: PackageManager.NameNotFoundException) { false }
    }

    private fun mimeToMediaType(mime: String, name: String): String {
        if (mime.startsWith("image/")) return "image"
        if (mime.startsWith("video/")) return "video"
        if (mime.startsWith("audio/")) return "audio"
        val ext = name.substringAfterLast('.', "").lowercase(java.util.Locale.US)
        if (ext in listOf("jpg", "jpeg", "png", "webp", "gif")) return "image"
        if (ext in listOf("mp4", "mkv", "avi", "mov", "3gp")) return "video"
        if (ext in listOf("mp3", "opus", "m4a", "wav", "aac", "ogg")) return "audio"
        if (ext in listOf("pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "zip", "rar", "apk")) return "document"
        if (mime.startsWith("application/") || mime.startsWith("text/")) return "document"
        return "unknown"
    }
}
