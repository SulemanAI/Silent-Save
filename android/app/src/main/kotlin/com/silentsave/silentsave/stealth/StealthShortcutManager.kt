package com.silentsave.silentsave.stealth

import android.app.StatusBarManager
import android.content.ComponentName
import android.content.Context
import android.graphics.drawable.Icon
import android.os.Build
import android.util.Log
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.drawable.IconCompat
import com.silentsave.silentsave.R
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Manages launcher dynamic shortcuts, pinned home-screen shortcuts (with optional
 * discreet labels), and Android 13+ 1-tap Quick Settings tile addition.
 */
object StealthShortcutManager {
    private const val TAG = "StealthShortcuts"

    fun publishDynamicShortcuts(context: Context) {
        try {
            val shortcuts = listOf(
                buildShortcutInfo(
                    context = context,
                    id = "stealth_photo",
                    mode = StealthTriggerDispatcher.MODE_PHOTO,
                    label = "Quick Photo"
                ),
                buildShortcutInfo(
                    context = context,
                    id = "stealth_video",
                    mode = StealthTriggerDispatcher.MODE_VIDEO,
                    label = "Quick Video"
                ),
                buildShortcutInfo(
                    context = context,
                    id = "stealth_audio",
                    mode = StealthTriggerDispatcher.MODE_AUDIO,
                    label = "Quick Audio"
                )
            )
            ShortcutManagerCompat.setDynamicShortcuts(context, shortcuts)
        } catch (e: Exception) {
            Log.w(TAG, "publishDynamicShortcuts failed: ${e.message}")
        }
    }

    fun isPinShortcutSupported(context: Context): Boolean {
        return try {
            ShortcutManagerCompat.isRequestPinShortcutSupported(context)
        } catch (_: Exception) {
            false
        }
    }

    fun pinShortcut(context: Context, mode: String, customLabel: String?): Boolean {
        if (!isPinShortcutSupported(context)) return false
        val normalizedMode = when (mode.lowercase()) {
            StealthTriggerDispatcher.MODE_VIDEO -> StealthTriggerDispatcher.MODE_VIDEO
            StealthTriggerDispatcher.MODE_AUDIO -> StealthTriggerDispatcher.MODE_AUDIO
            else -> StealthTriggerDispatcher.MODE_PHOTO
        }
        val effectiveLabel = customLabel?.trim()?.takeIf { it.isNotEmpty() }
            ?: defaultLabelForMode(normalizedMode)
        val id = "pinned_${normalizedMode}_${System.currentTimeMillis()}"

        return try {
            val info = buildShortcutInfo(
                context = context,
                id = id,
                mode = normalizedMode,
                label = effectiveLabel
            )
            ShortcutManagerCompat.requestPinShortcut(context, info, null)
        } catch (e: Exception) {
            Log.e(TAG, "pinShortcut failed: ${e.message}")
            false
        }
    }

    fun requestAddQuickSettingsTile(context: Context, callback: (String) -> Unit) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            callback("manual_required")
            return
        }

        val statusBarManager = context.getSystemService(StatusBarManager::class.java)
        if (statusBarManager == null) {
            callback("error")
            return
        }

        val answered = AtomicBoolean(false)
        try {
            statusBarManager.requestAddTileService(
                ComponentName(context, StealthCaptureTileService::class.java),
                context.getString(R.string.qs_stealth_tile_label),
                Icon.createWithResource(context, R.drawable.ic_qs_stealth_capture),
                context.mainExecutor
            ) { resultCode ->
                if (!answered.compareAndSet(false, true)) return@requestAddTileService
                val status = when (resultCode) {
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ADDED -> "added"
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ALREADY_ADDED -> "already_added"
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_NOT_ADDED -> "denied"
                    else -> "error"
                }
                callback(status)
            }
        } catch (e: Exception) {
            Log.e(TAG, "requestAddTileService failed: ${e.message}")
            if (answered.compareAndSet(false, true)) {
                callback("error")
            }
        }
    }

    private fun buildShortcutInfo(
        context: Context,
        id: String,
        mode: String,
        label: String
    ): ShortcutInfoCompat {
        val iconRes = when (mode) {
            StealthTriggerDispatcher.MODE_VIDEO -> R.drawable.ic_shortcut_video
            StealthTriggerDispatcher.MODE_AUDIO -> R.drawable.ic_shortcut_audio
            else -> R.drawable.ic_shortcut_photo
        }
        return ShortcutInfoCompat.Builder(context, id)
            .setShortLabel(label)
            .setLongLabel(label)
            .setIcon(IconCompat.createWithResource(context, iconRes))
            .setIntent(StealthTriggerActivity.createIntent(context, mode))
            .build()
    }

    private fun defaultLabelForMode(mode: String): String = when (mode) {
        StealthTriggerDispatcher.MODE_VIDEO -> "Quick Video"
        StealthTriggerDispatcher.MODE_AUDIO -> "Quick Audio"
        else -> "Quick Photo"
    }
}
