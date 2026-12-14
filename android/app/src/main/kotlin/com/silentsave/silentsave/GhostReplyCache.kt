package com.silentsave.silentsave

import android.app.Notification
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.util.Log

/**
 * In-memory cache of active Android notification inline-reply actions
 * (`PendingIntent` + `RemoteInput`) keyed by `(packageName, cleanChatTitle)`.
 *
 * Also tracks recently dispatched Ghost Replies for 30s so any local echo
 * reposted by WhatsApp / Instagram in MessagingStyle is suppressed cleanly.
 */
object GhostReplyCache {
    private const val TAG = "GhostReplyCache"
    private const val MAX_ENTRIES = 120
    private const val MAX_RECENT_SENT = 60
    private const val ECHO_WINDOW_MS = 30_000L

    data class GhostReplyEntry(
        val actionIntent: PendingIntent,
        val remoteInputs: Array<RemoteInput>,
        val capturedAtMs: Long
    )

    private data class RecentSentReply(
        val key: String,
        val normalizedText: String,
        val sentAtMs: Long
    )

    private val lock = Any()
    private val cache = object : LinkedHashMap<String, GhostReplyEntry>(32, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, GhostReplyEntry>?): Boolean {
            return size > MAX_ENTRIES
        }
    }
    private val recentSent = ArrayList<RecentSentReply>(16)

    fun normalizeApp(app: String): String {
        val lower = app.trim().lowercase()
        return when {
            lower == "whatsapp" -> "com.whatsapp"
            lower == "instagram" -> "com.instagram.android"
            lower.isEmpty() -> ""
            else -> lower
        }
    }

    fun buildKey(app: String, chatTitle: String): String {
        val normApp = normalizeApp(app)
        val normChat = chatTitle.trim().replace(Regex("\\s+"), " ").lowercase()
        return "$normApp||$normChat"
    }

    /**
     * Extracts a `RemoteInput` reply action from [notification] and caches it.
     * Ignores group summary notifications which do not belong to a single chat.
     */
    fun captureFromNotification(
        packageName: String,
        chatTitle: String,
        notification: Notification?
    ): Boolean {
        if (notification == null || chatTitle.isBlank()) return false
        if ((notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0) return false

        val allActions = ArrayList<Notification.Action>()
        notification.actions?.let { allActions.addAll(it) }
        try {
            Notification.WearableExtender(notification).actions?.let { allActions.addAll(it) }
        } catch (_: Exception) {}

        val candidates = allActions.filter { action ->
            action.actionIntent != null && !action.remoteInputs.isNullOrEmpty()
        }
        if (candidates.isEmpty()) return false

        val chosen = candidates.firstOrNull { action ->
            val titleMatch = action.title?.toString()?.lowercase()?.contains("reply") == true
            val keyMatch = action.remoteInputs.any {
                it.resultKey?.lowercase()?.contains("reply") == true
            }
            titleMatch || keyMatch
        } ?: candidates.first()

        val key = buildKey(packageName, chatTitle)
        val entry = GhostReplyEntry(
            actionIntent = chosen.actionIntent,
            remoteInputs = chosen.remoteInputs,
            capturedAtMs = System.currentTimeMillis()
        )
        synchronized(lock) {
            cache[key] = entry
        }
        Log.d(TAG, "Cached Ghost Reply token for key='$key'")
        return true
    }

    fun getAvailability(app: String, chatTitle: String): Map<String, Any?> {
        val key = buildKey(app, chatTitle)
        val entry = synchronized(lock) { cache[key] }
        return mapOf(
            "available" to (entry != null),
            "capturedAtMs" to entry?.capturedAtMs
        )
    }

    fun recordSentReply(app: String, chatTitle: String, text: String) {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return
        val key = buildKey(app, chatTitle)
        val now = System.currentTimeMillis()
        synchronized(lock) {
            recentSent.removeAll { now - it.sentAtMs > ECHO_WINDOW_MS }
            recentSent.add(
                RecentSentReply(
                    key = key,
                    normalizedText = trimmed.lowercase(),
                    sentAtMs = now
                )
            )
            while (recentSent.size > MAX_RECENT_SENT) {
                recentSent.removeAt(0)
            }
        }
    }

    fun hasRecentSentReply(packageName: String, chatTitle: String): Boolean {
        val key = buildKey(packageName, chatTitle)
        val now = System.currentTimeMillis()
        synchronized(lock) {
            recentSent.removeAll { now - it.sentAtMs > ECHO_WINDOW_MS }
            return recentSent.any { it.key == key }
        }
    }

    fun wasRecentlySent(packageName: String, chatTitle: String, text: String): Boolean {
        val normText = text.trim().lowercase()
        if (normText.isEmpty()) return false
        val key = buildKey(packageName, chatTitle)
        val now = System.currentTimeMillis()
        synchronized(lock) {
            recentSent.removeAll { now - it.sentAtMs > ECHO_WINDOW_MS }
            return recentSent.any { it.key == key && it.normalizedText == normText }
        }
    }

    fun sendReply(
        context: Context,
        app: String,
        chatTitle: String,
        text: String
    ): Map<String, Any?> {
        val cleanText = text.trim()
        if (cleanText.isEmpty()) {
            return mapOf("success" to false, "status" to "empty")
        }

        val key = buildKey(app, chatTitle)
        val entry = synchronized(lock) { cache[key] }
            ?: return mapOf("success" to false, "status" to "no_token")

        val fillInIntent = Intent()
        val bundle = Bundle()
        for (input in entry.remoteInputs) {
            bundle.putCharSequence(input.resultKey, cleanText)
        }
        RemoteInput.addResultsToIntent(entry.remoteInputs, fillInIntent, bundle)

        recordSentReply(app, chatTitle, cleanText)

        return try {
            entry.actionIntent.send(context, 0, fillInIntent)
            Log.i(TAG, "✓ Ghost Reply dispatched for '$chatTitle' ($app)")
            mapOf("success" to true, "status" to "sent")
        } catch (e: PendingIntent.CanceledException) {
            Log.w(TAG, "Ghost Reply token expired for '$chatTitle': ${e.message}")
            synchronized(lock) { cache.remove(key) }
            mapOf("success" to false, "status" to "expired")
        } catch (e: Exception) {
            Log.e(TAG, "Ghost Reply dispatch error for '$chatTitle': ${e.message}")
            mapOf(
                "success" to false,
                "status" to "error",
                "message" to (e.message ?: "Unknown error")
            )
        }
    }
}
